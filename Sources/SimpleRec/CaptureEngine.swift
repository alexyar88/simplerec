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
    var videoTime: CMTime = .invalid
    var audioTime: CMTime = .invalid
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

/// The microphone can deliver while a video frame is rendering. The capture queue owns the writer until finalization.
/// Preview frames go directly to AVCaptureVideoPreviewLayer; the UI polls only metrics.
/// Sendability is enforced by that queue, the snapshot lock, and the main-actor event handler.
final class CaptureEngine: NSObject, CaptureDriving, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    @MainActor var onEvent: ((CaptureEvent) -> Void)?
    private let queue = DispatchQueue(label: "com.simplerec.capture", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.simplerec.microphone", qos: .userInitiated)
    private let capturedAudio = CaptureAudioBuffer()
    private let snapshotLock = NSLock()
    private var snapshot = CaptureSnapshot()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var options = RecordingOptions()
    private var recorder: RecordingWriter?
    private var pending: (folder: URL, options: RecordingOptions, earliestPTS: CMTime)?
    private var pendingSince: TimeInterval = 0
    private var lastVideo: TimeInterval = 0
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
                $0.videoTime = .invalid; $0.audioTime = .invalid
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
                        self.audioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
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
                // Re-prime a lagging device pair before arming a new take. Never shift one track's timestamps.
                let latest = self.readSnapshot()
                if options.includeAudio, latest.videoTime.isNumeric, latest.audioTime.isNumeric,
                   abs((latest.audioTime - latest.videoTime).seconds) >= 1 {
                    self.session.stopRunning()
                    self.session.startRunning()
                    guard self.session.isRunning else {
                        self.captureFailed("Не удалось возобновить захват с камеры и микрофона.")
                        return
                    }
                }
                guard let clock = self.session.synchronizationClock else {
                    throw RecordingError.message("Камера ещё не готова к записи.")
                }
                let startTime = CMClockGetTime(clock)
                guard startTime.isNumeric else { throw RecordingError.message("Не удалось получить время начала записи.") }
                self.pending = (folder, options, startTime)
                self.pendingSince = ProcessInfo.processInfo.systemUptime
                self.options = options
                self.capturedAudio.reset(startingAt: options.includeAudio ? startTime : nil)
                self.captureDrops = 0
                self.update { $0.seconds = 0; $0.bytes = 0; $0.fileName = ""; $0.droppedFrames = 0 }
            } catch { self.emit(.failed(error.localizedDescription)) }
        }
    }
    func stop() { queue.async { [weak self] in self?.finish(warning: nil) } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            let power = connection.audioChannels.map(\.averagePowerLevel).max() ?? -80
            update {
                if $0.connected {
                    $0.audioLevel = min(1, max(0, pow(10, power / 20)))
                    $0.audioTime = sampleBuffer.presentationTimeStamp
                }
            }
            if capturedAudio.offer(sampleBuffer) {
                queue.async { [weak self] in self?.audioAvailable() }
            }
            return
        }
        autoreleasepool {
            do {
                guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                lastVideo = ProcessInfo.processInfo.systemUptime
                let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                let timestamp = sampleBuffer.presentationTimeStamp
                if let request = pending {
                    guard timestamp.isNumeric, timestamp >= request.earliestPTS else { return }
                    if request.options.includeAudio {
                        guard let firstAudio = capturedAudio.first, firstAudio.presentationTimeStamp <= timestamp else { return }
                    }
                    recorder = try RecordingWriter(folder: request.folder, source: size, options: request.options, context: context)
                    pending = nil
                }
                if let writer = recorder {
                    let firstFrame = writer.frameCount == 0
                    let appended = try writer.appendVideo(buffer, at: timestamp, duration: sampleBuffer.duration)
                    if firstFrame && appended {
                        update { $0.fileName = writer.finalURL.lastPathComponent }
                        emit(.started(writer.finalURL.lastPathComponent))
                    }
                    try drainAudio()
                    update { $0.seconds = writer.duration; $0.droppedFrames = writer.droppedFrames + captureDrops }
                }
                let geometry = CropGeometry(source: size, options: options)
                update {
                    $0.videoTime = timestamp
                    if $0.sourceSize != size || $0.outputSize != geometry.output {
                        $0.sourceSize = size; $0.outputSize = geometry.output; $0.revision += 1
                    }
                }
            } catch { interrupt(error.localizedDescription) }
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if recorder != nil { captureDrops += 1; update { $0.droppedFrames += 1 } }
    }
    private func audioAvailable() {
        guard !finishing else { return }
        if capturedAudio.overflowed {
            interrupt("Кодировщик не успевает записывать звук.")
            return
        }
        do { try drainAudio() } catch { interrupt(error.localizedDescription) }
    }
    private func drainAudio() throws {
        guard let recorder, recorder.frameCount > 0 else { return }
        // Yield to video and control events even when the microphone keeps adding packets.
        for _ in 0..<capturedAudio.count {
            guard let sample = capturedAudio.first else { break }
            if try recorder.appendAudioIfReady(sample) == .retry { return }
            capturedAudio.removeFirst()
        }
    }
    private func checkHealth() {
        let now = ProcessInfo.processInfo.systemUptime
        if (pending != nil || recorder?.frameCount == 0), now - pendingSince > 5 {
            let reason = options.includeAudio ? "Не удалось получить синхронные данные с камеры и микрофона." : "Камера не передаёт кадры."
            captureFailed("\(reason) Запись не началась."); return
        }
        guard let recorder else { return }
        let bytes = FileSpace.bytes(at: recorder.partialURL)
        let free = FileSpace.available(at: recorder.folder)
        update { $0.bytes = bytes; $0.freeBytes = free }
        if now - lastVideo > 3 { captureFailed("Камера перестала передавать изображение."); return }
        if options.includeAudio, now - capturedAudio.lastArrival > 3 { captureFailed("Микрофон перестал передавать звук."); return }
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
        if pending != nil {
            pending = nil
            capturedAudio.reset(startingAt: nil)
            emit(.failed(warning ?? "Запись остановлена до первого кадра.")); return
        }
        guard let writer = recorder else { return }
        recorder = nil
        finishing = true
        emit(.finishing(warning))
        let savedFolder = writer.folder.path
        let callbackQueue = queue
        let audio = capturedAudio
        Task.detached(priority: .userInitiated) { [weak self] in
            let finalWarning = await Self.finishAudio(audio, for: writer, warning: warning)
            do {
                let result = try await writer.finish { [weak self] progress in self?.emit(.audioProcessing(progress)) }
                callbackQueue.async { [weak self] in self?.finishing = false; self?.emit(.saved(result, warning: finalWarning)) }
            } catch {
                let message = writer.frameCount == 0 ? (warning ?? error.localizedDescription)
                    : "\(error.localizedDescription)\nНезавершённые данные оставлены в \(savedFolder). Используйте «Восстановить запись»."
                callbackQueue.async { [weak self] in
                    self?.finishing = false
                    self?.emit(.failed(message))
                }
            }
        }
    }

    private static func finishAudio(_ audio: CaptureAudioBuffer, for writer: RecordingWriter, warning: String?) async -> String? {
        defer { audio.reset(startingAt: nil) }
        writer.markVideoFinished()
        guard writer.manifest.includesAudio, let end = writer.videoEndTime else { return warning }
        // A microphone packet covering the last video frame can arrive after Stop.
        // Only this task consumes audio until the detached writer has finished.
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        let issue: String? = warning ?? (audio.overflowed ? "Кодировщик не успел сохранить весь звук." : nil)
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let written = writer.audioEndTime, written >= end { return issue }
            if let sample = audio.first {
                if sample.presentationTimeStamp >= end {
                    if let written = writer.audioEndTime, (end - written).seconds < 0.05 { return issue }
                    return issue ?? "В конце записи отсутствует часть звука."
                }
                do {
                    if try writer.appendAudioIfReady(sample) != .retry {
                        audio.removeFirst()
                        continue
                    }
                } catch { return issue ?? error.localizedDescription }
            } else if issue != nil { return issue }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return issue ?? "Не удалось сохранить последнюю часть звука. Проверьте конец записи."
    }
}

/// The microphone produces packets. Only the current owner of the writer consumes them.
/// The lock is never held while rendering or appending to AVAssetWriter.
private final class CaptureAudioBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var earliestPTS: CMTime?
    private var samples: [CMSampleBuffer] = []
    private var full = false
    private var receivedAt: TimeInterval = 0

    var first: CMSampleBuffer? { lock.withLock { samples.first } }
    var count: Int { lock.withLock { samples.count } }
    var overflowed: Bool { lock.withLock { full } }
    var lastArrival: TimeInterval { lock.withLock { receivedAt } }

    func reset(startingAt time: CMTime?) {
        lock.withLock {
            earliestPTS = time
            samples.removeAll(keepingCapacity: true)
            full = false
            receivedAt = ProcessInfo.processInfo.systemUptime
        }
    }

    func removeFirst() { lock.withLock { _ = samples.removeFirst() } }

    /// Wake the consumer on the first buffer or on overflow, even if it is busy encoding video.
    func offer(_ sample: CMSampleBuffer) -> Bool {
        lock.withLock {
            guard let earliestPTS, !full else { return false }
            let time = sample.presentationTimeStamp
            guard time.isNumeric, CMSampleBufferDataIsReady(sample), sample.numSamples > 0 else { return false }
            if time < earliestPTS && (!sample.duration.isNumeric || time + sample.duration <= earliestPTS) { return false }
            receivedAt = ProcessInfo.processInfo.systemUptime
            guard samples.count < 256 else { full = true; return true }
            let wake = samples.isEmpty
            samples.append(sample)
            return wake
        }
    }
}
