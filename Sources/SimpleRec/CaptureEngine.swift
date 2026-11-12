import AppKit
import AVFoundation
import CoreImage
import SimpleRecCore

struct CaptureDeviceChoice: Identifiable, Hashable {
    let id: String
    let name: String
}

struct CaptureSnapshot {
    var revision = 0
    var connected = false
    var sourceSize = CGSize.zero
    var outputSize = CGSize.zero
    var audioLevel: Float = 0
    var seconds: Double = 0
    var bytes: Int64 = 0
    var droppedFrames = 0
    var fileName = ""
    var freeBytes: Int64 = 0
}

enum CaptureEvent: Sendable {
    case connected
    case started(String)
    case finishing(String?)
    case audioProcessing(Double)
    case saved(RecordingResult, warning: String?)
    case failed(String)
}

protocol CaptureDriving: AnyObject {
    @MainActor var onEvent: ((CaptureEvent) -> Void)? { get set }
    var previewSession: AVCaptureSession? { get }
    var availableCameras: [CaptureDeviceChoice] { get }
    var availableMicrophones: [CaptureDeviceChoice] { get }
    func readSnapshot() -> CaptureSnapshot
    func updateOptions(_ value: RecordingOptions)
    func connect(cameraID: String, microphoneID: String, options: RecordingOptions)
    func disconnect()
    func start(folder: URL, options: RecordingOptions)
    func stop()
}

/// Configuration, sample delivery and writer state all live on one serial queue.
/// Preview frames go directly to AVCaptureVideoPreviewLayer; the UI polls only metrics.
/// Sendability is enforced by that queue, the snapshot lock, and the main-actor event handler.
final class CaptureEngine: NSObject, CaptureDriving, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    @MainActor var onEvent: ((CaptureEvent) -> Void)?
    private let queue = DispatchQueue(label: "com.simplerec.capture", qos: .userInitiated)
    private let snapshotLock = NSLock()
    private var snapshot = CaptureSnapshot()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var options = RecordingOptions()
    private var recorder: RecordingWriter?
    private var pending: (URL, RecordingOptions)?
    private var pendingSince: CFAbsoluteTime = 0
    private var pendingAudio: [CMSampleBuffer] = []
    private var lastVideo: CFAbsoluteTime = 0
    private var lastAudio: CFAbsoluteTime = 0
    private var finishing = false
    private var captureDrops = 0
    private var monitor: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        observers.append(NotificationCenter.default.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.queue.async { [weak self] in self?.captureFailed("Ошибка камеры: \(error?.localizedDescription ?? "поток остановлен")") }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: nil) { [weak self] note in
            guard let device = note.object as? AVCaptureDevice else { return }
            self?.queue.async { [weak self] in
                guard let self, self.session.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).contains(where: { $0.device.uniqueID == device.uniqueID }) else { return }
                self.captureFailed("Устройство «\(device.localizedName)» отключено.")
            }
        })
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkHealth() }
        timer.resume()
        monitor = timer
    }

    deinit {
        monitor?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }
    static func cameras() -> [CaptureDeviceChoice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                        mediaType: .video, position: .unspecified).devices.map { .init(id: $0.uniqueID, name: $0.localizedName) }
    }
    static func microphones() -> [CaptureDeviceChoice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.map { .init(id: $0.uniqueID, name: $0.localizedName) }
    }
    var previewSession: AVCaptureSession? { session }
    var availableCameras: [CaptureDeviceChoice] { Self.cameras() }
    var availableMicrophones: [CaptureDeviceChoice] { Self.microphones() }
    func readSnapshot() -> CaptureSnapshot {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        return snapshot
    }
    private func update(_ change: (inout CaptureSnapshot) -> Void) {
        snapshotLock.lock(); defer { snapshotLock.unlock() }; change(&snapshot)
    }
    private func emit(_ event: CaptureEvent) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
    func updateOptions(_ value: RecordingOptions) {
        queue.async { [weak self] in
            guard let self, self.recorder == nil, self.pending == nil, !self.finishing else { return }
            self.options = value
        }
    }
    func connect(cameraID: String, microphoneID: String, options: RecordingOptions) {
        queue.async { [weak self] in
            guard let self, self.recorder == nil, self.pending == nil, !self.finishing else { return }
            self.options = options
            self.session.stopRunning()
            self.update {
                $0.connected = false; $0.revision += 1; $0.audioLevel = 0
                $0.sourceSize = .zero; $0.outputSize = .zero
            }
            do {
                guard let camera = AVCaptureDevice(uniqueID: cameraID) ?? AVCaptureDevice.default(for: .video) else {
                    throw RecordingError.message("Камера не найдена. Подключите камеру и обновите устройства.")
                }
                self.session.beginConfiguration()
                self.session.inputs.forEach(self.session.removeInput)
                self.session.outputs.forEach(self.session.removeOutput)
                if self.session.canSetSessionPreset(.hd1920x1080) { self.session.sessionPreset = .hd1920x1080 }
                else { self.session.sessionPreset = .high }
                do {
                    let input = try AVCaptureDeviceInput(device: camera)
                    guard self.session.canAddInput(input) else { throw RecordingError.message("Выбранная камера недоступна.") }
                    self.session.addInput(input)
                    if options.includeAudio {
                        guard let mic = AVCaptureDevice(uniqueID: microphoneID) ?? AVCaptureDevice.default(for: .audio) else {
                            throw RecordingError.message("Микрофон не найден. Выберите устройство или явно отключите запись звука.")
                        }
                        let micInput = try AVCaptureDeviceInput(device: mic)
                        guard self.session.canAddInput(micInput) else { throw RecordingError.message("Выбранный микрофон недоступен.") }
                        self.session.addInput(micInput)
                        guard self.session.canAddOutput(self.audioOutput) else { throw RecordingError.message("Не удалось подключить звук.") }
                        self.session.addOutput(self.audioOutput)
                        self.audioOutput.setSampleBufferDelegate(self, queue: self.queue)
                    }
                    self.videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    self.videoOutput.alwaysDiscardsLateVideoFrames = true
                    guard self.session.canAddOutput(self.videoOutput) else { throw RecordingError.message("Не удалось подключить видеопоток.") }
                    self.session.addOutput(self.videoOutput)
                    self.videoOutput.setSampleBufferDelegate(self, queue: self.queue)
                    if let connection = self.videoOutput.connection(with: .video) {
                        // Rotation is applied once, before cropping, by the writer and preview.
                        if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
                        if connection.isVideoMirroringSupported {
                            connection.automaticallyAdjustsVideoMirroring = false
                            connection.isVideoMirrored = false
                        }
                    }
                    try camera.lockForConfiguration()
                    if camera.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                        camera.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                        camera.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                    }
                    camera.unlockForConfiguration()
                    self.session.commitConfiguration()
                } catch { self.session.commitConfiguration(); throw error }
                self.session.startRunning()
                self.lastVideo = CFAbsoluteTimeGetCurrent()
                self.lastAudio = self.lastVideo
                self.update { $0.connected = self.session.isRunning }
                guard self.session.isRunning else { throw RecordingError.message("Не удалось запустить камеру.") }
                self.emit(.connected)
            } catch { self.emit(.failed(error.localizedDescription)) }
        }
    }
    func disconnect() {
        queue.async { [weak self] in
            guard let self, self.recorder == nil, !self.finishing, self.pending == nil else { return }
            self.session.stopRunning()
            self.update { $0.connected = false; $0.revision += 1; $0.audioLevel = 0 }
        }
    }
    func start(folder: URL, options: RecordingOptions) {
        queue.async { [weak self] in
            guard let self, self.recorder == nil, self.pending == nil, !self.finishing else { return }
            do {
                guard self.session.isRunning else { throw RecordingError.message("Сначала включите камеру.") }
                try FileSpace.prepare(folder)
                self.pending = (folder, options)
                self.pendingSince = CFAbsoluteTimeGetCurrent()
                self.options = options
                self.pendingAudio.removeAll()
                self.captureDrops = 0
                self.update { $0.seconds = 0; $0.bytes = 0; $0.fileName = ""; $0.droppedFrames = 0 }
            } catch { self.emit(.failed(error.localizedDescription)) }
        }
    }
    func stop() { queue.async { [weak self] in self?.finish(warning: nil) } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        autoreleasepool {
            do {
                if output === videoOutput {
                    guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    lastVideo = now
                    let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                    if let request = pending {
                        pending = nil
                        let writer = try RecordingWriter(folder: request.0, source: size, options: request.1, context: context)
                        recorder = writer
                        update { $0.fileName = writer.finalURL.lastPathComponent }
                        emit(.started(writer.finalURL.lastPathComponent))
                    }
                    if let writer = recorder {
                        _ = try writer.appendVideo(buffer, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                        try drainAudio()
                        update { $0.seconds = writer.duration; $0.droppedFrames = writer.droppedFrames + captureDrops }
                    }
                    let geometry = CropGeometry(source: size, options: options)
                    update {
                        if $0.sourceSize != size || $0.outputSize != geometry.output {
                            $0.sourceSize = size; $0.outputSize = geometry.output; $0.revision += 1
                        }
                    }
                } else {
                    lastAudio = CFAbsoluteTimeGetCurrent()
                    let power = connection.audioChannels.map(\.averagePowerLevel).max() ?? -80
                    update { $0.audioLevel = min(1, max(0, pow(10, power / 20))) }
                    if recorder != nil {
                        pendingAudio.append(sampleBuffer)
                        try drainAudio()
                        if pendingAudio.count > 50 { interrupt("Кодировщик не успевает записывать звук. Доступная часть сохранена."); return }
                    }
                }
            } catch { interrupt(error.localizedDescription) }
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if recorder != nil { captureDrops += 1; update { $0.droppedFrames += 1 } }
    }
    private func drainAudio() throws {
        guard let recorder else { pendingAudio.removeAll(); return }
        while let sample = pendingAudio.first, recorder.audioReady {
            _ = try recorder.appendAudio(sample)
            pendingAudio.removeFirst()
        }
    }
    private func checkHealth() {
        let now = CFAbsoluteTimeGetCurrent()
        if pending != nil, now - pendingSince > 5 {
            pending = nil; emit(.failed("Камера не передаёт кадры. Запись не началась.")); return
        }
        guard let recorder else { return }
        let bytes = FileSpace.bytes(at: recorder.partialURL)
        let free = FileSpace.available(at: recorder.folder)
        update { $0.bytes = bytes; $0.freeBytes = free }
        if now - lastVideo > 3 { captureFailed("Камера перестала передавать изображение."); return }
        if options.includeAudio, now - lastAudio > 3 { captureFailed("Микрофон перестал передавать звук."); return }
        if !FileManager.default.fileExists(atPath: recorder.partialURL.path) {
            interrupt("Файл записи больше недоступен. Проверьте подключение диска."); return
        }
        if free < 256 * 1_024 * 1_024 { interrupt("Место на диске заканчивается. Запись остановлена для завершения файла.") }
    }
    private func interrupt(_ message: String) {
        if recorder != nil || pending != nil { finish(warning: message) }
        else if !finishing { emit(.failed(message)) }
    }
    private func captureFailed(_ message: String) {
        update { $0.connected = false; $0.revision += 1; $0.audioLevel = 0 }
        interrupt(message)
        session.stopRunning()
    }
    private func finish(warning: String?) {
        guard !finishing else { return }
        if pending != nil { pending = nil; emit(.failed(warning ?? "Запись остановлена до первого кадра.")); return }
        guard let writer = recorder else { return }
        var finalWarning = warning
        writer.markVideoFinished()
        // Bounded drain: it never grows with recording duration.
        let deadline = CFAbsoluteTimeGetCurrent() + 2
        while !pendingAudio.isEmpty, CFAbsoluteTimeGetCurrent() < deadline {
            do { try drainAudio() } catch { finalWarning = error.localizedDescription; break }
            if !pendingAudio.isEmpty { Thread.sleep(forTimeInterval: 0.005) }
        }
        if !pendingAudio.isEmpty { finalWarning = "Не удалось сохранить последнюю часть звука. Проверьте конец записи." }
        pendingAudio.removeAll()
        recorder = nil
        finishing = true
        emit(.finishing(finalWarning))
        let capturedWarning = finalWarning
        let savedFolder = writer.folder.path
        let callbackQueue = queue
        Task { [weak self] in
            do {
                let result = try await writer.finish { [weak self] progress in self?.emit(.audioProcessing(progress)) }
                callbackQueue.async { [weak self] in self?.finishing = false; self?.emit(.saved(result, warning: capturedWarning)) }
            } catch {
                callbackQueue.async { [weak self] in
                    self?.finishing = false
                    self?.emit(.failed("\(error.localizedDescription)\nНезавершённые данные оставлены в \(savedFolder). Используйте «Восстановить запись»."))
                }
            }
        }
    }
}
