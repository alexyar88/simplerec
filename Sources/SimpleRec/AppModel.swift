import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import SimpleRecCore

enum RecordingPhase: Equatable {
    case idle, preparing, countdown(Int), starting, recording, finishing
    var busy: Bool { self != .idle }
}

enum AppSheet: String, Identifiable {
    case script, settings, shortcuts, recovery
    var id: String { rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            if oldValue.recording != settings.recording { settings.rememberCurrentCamera() }
            scheduleSave()
            if oldValue.autoScroll && !settings.autoScroll { playing = false; textFinished = false }
            if oldValue.recording != settings.recording, !phase.busy { engine.updateOptions(settings.recording) }
            if oldValue.script != settings.script || oldValue.layout.fontSize != settings.layout.fontSize { scriptFitsViewport = false }
            if oldValue.script != settings.script { updateScriptMetrics(); resetPrompter() }
            if oldValue.microphoneID != settings.microphoneID || oldValue.recording.includeAudio != settings.recording.includeAudio {
                deviceChanged()
            }
            if oldValue.recording.includeAudio != settings.recording.includeAudio { updateTimer() }
        }
    }
    @Published var sheet: AppSheet?
    @Published var appearanceOpen = false
    @Published var controlsAvailableHeight: CGFloat = 800
    @Published private(set) var wordCount = 0
    @Published private(set) var hasScript = false
    @Published var permissionHelp = false
    @Published var phase: RecordingPhase = .idle { didSet { updateTimer() } }
    @Published private(set) var audioProcessingProgress: Double?
    @Published var cameras: [CaptureDeviceChoice] = []
    @Published var microphones: [CaptureDeviceChoice] = []
    @Published var connecting = false
    @Published private(set) var connectionStatus = "Подключаем камеру…"
    @Published var connected = false { didSet { updateTimer() } }
    var previewSession: AVCaptureSession? { engine.previewSession }
    @Published var outputSize = CGSize.zero
    @Published var sourceSize = CGSize.zero
    let audioMeter = AudioMeterState()
    // Keep sample precision for the prompter's half-second lead-in.
    var seconds: Double = 0 {
        willSet { if Int(seconds) != Int(newValue) { objectWillChange.send() } }
    }
    @Published var bytes: Int64 = 0
    @Published var droppedFrames = 0
    @Published var fileName = "Новая запись.mp4"
    @Published var lastFile: URL?
    @Published private(set) var savedFileMessage = "Видео сохранено"
    @Published private(set) var savedFileWasInterrupted = false
    @Published private(set) var savedFileDetails = ""
    @Published private(set) var savedAudioWarning: String?
    @Published var notice = "Камера выключена"
    @Published var errorMessage: String?
    @Published var playing = false { didSet { updateTimer() } }
    let prompterPosition = PrompterPosition()
    var scrollOffset: Double {
        get { prompterPosition.offset }
        set {
            let previous = prompterPosition.offset
            guard previous != newValue else { return }
            // Only the floating text needs each fractional step. The desk shows whole percentages.
            if Int(scriptProgress * 100) != Int(progress(at: newValue) * 100) || (previous < 1) != (newValue < 1) {
                objectWillChange.send()
            }
            prompterPosition.offset = newValue
        }
    }
    @Published var textFinished = false
    @Published private(set) var scriptFitsViewport = false
    @Published var recoveries: [RecoverableRecording] = []
    @Published private(set) var scanningRecovery = false
    @Published private(set) var recoveryScanError: String?
    @Published var recoveringID: UUID?
    var textHeight: Double = 100
    var paragraphOffsets: [Double] = [0]
    var onSafeToQuit: ((Bool) -> Void)?
    var onArrangeWindows: (() -> Void)?
    var onShowControls: (() -> Void)?
    let engine: any CaptureDriving
    private let preferences: UserDefaults
    private let authorizeMedia: (AVMediaType) async -> Bool
    private let prepareFolder: (URL) async throws -> Void
    private let countdownDelay: () async throws -> Void
    private var revision = -1
    private var timer: Timer?
    private var updatesEnabled = false
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var countdownTask: Task<Void, Never>?
    private var preparationID: UUID?
    private var connectionTask: Task<Void, Never>?
    private var intentionallyDisconnected = false
    private var folderScanTask: Task<Void, Never>?
    private var folderScanID: UUID?
    private var lastRecoveryFolder: URL?
    private var persistence: DispatchWorkItem?
    private var activity: NSObjectProtocol?
    private var keyboardMonitor: Any?
    private var layoutKey = "default"
    private var scopedFolder: URL?
    private var needsReconnect = false
    @Published var freeBytes: Int64 = 0

    init(engine: any CaptureDriving = CaptureEngine(), preferences: UserDefaults = .standard,
         runUpdates: Bool = true, authorizeMedia: ((AVMediaType) async -> Bool)? = nil,
         prepareFolder: @escaping (URL) async throws -> Void = { folder in
             try await Task.detached(priority: .userInitiated) { try FileSpace.prepare(folder) }.value
         }, countdownDelay: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 1_000_000_000) }) {
        self.engine = engine
        self.preferences = preferences
        self.authorizeMedia = authorizeMedia ?? Self.authorize
        self.prepareFolder = prepareFolder
        self.countdownDelay = countdownDelay
        if let data = preferences.data(forKey: "settings.v1"),
           let loaded = try? JSONDecoder().decode(AppSettings.self, from: data) { settings = loaded }
        else {
            if let damaged = preferences.data(forKey: "settings.v1") {
                preferences.set(damaged, forKey: "settings.unreadable")
            }
            if let backup = preferences.data(forKey: "settings.backup"),
               let loaded = try? JSONDecoder().decode(AppSettings.self, from: backup) {
                settings = loaded
                errorMessage = "Не удалось прочитать последние настройки. Восстановлена предыдущая копия; проверьте текст перед записью."
            } else {
                settings = AppSettings()
                if preferences.data(forKey: "settings.v1") != nil {
                    errorMessage = "Файл настроек повреждён. Исходные данные сохранены для восстановления. Проверьте сценарий и папку записи."
                }
            }
        }
        settings.prepareCameraProfiles()
        // The old coupled-drag control is retired; both elements remain individually movable.
        settings.layout.moveTogether = false
        for key in settings.layouts.keys { settings.layouts[key]?.moveTogether = false }
        if settings.workspace == nil {
            var workspace = WorkspaceSettings()
            workspace.showPreview = settings.layout.showPreview
            workspace.previewOpacity = settings.layout.opacity
            settings.workspace = workspace
        }
        if settings.folderPath.isEmpty {
            settings.folderPath = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!.appendingPathComponent("SimpleRec").path
        }
        if let bookmark = settings.folderBookmark {
            var stale = false
            if let folder = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], bookmarkDataIsStale: &stale) {
                if folder.startAccessingSecurityScopedResource() { scopedFolder = folder }
                settings.folderPath = folder.path
            }
        }
        engine.onEvent = { [weak self] event in self?.handle(event) }
        updateScriptMetrics()
        refreshDevices()
        engine.updateOptions(settings.recording)
        if runUpdates {
            updatesEnabled = true
            updateTimer()
            let recoveryTimer = Timer(timeInterval: 10, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.scanRecovery(isPeriodic: true)
                }
            }
            RunLoop.main.add(recoveryTimer, forMode: .common)
            installKeyboard()
            scanRecovery()
        }
    }
    var folder: URL { URL(fileURLWithPath: settings.folderPath, isDirectory: true) }
    var workspace: WorkspaceSettings {
        get { settings.workspace ?? WorkspaceSettings() }
        set {
            let previous = settings.workspace ?? WorkspaceSettings()
            let visibilityChanged = previous.showPrompter != newValue.showPrompter || previous.showPreview != newValue.showPreview
            if previous.showPrompter && !newValue.showPrompter && phase == .idle { playing = false }
            settings.workspace = newValue
            if visibilityChanged { flushSettings() }
        }
    }
    var status: String {
        switch phase {
        case .idle:
            if connecting { return connectionStatus }
            if playing { return "Прокрутка текста · запись не идёт" }
            return notice
        case .preparing: return "Проверка папки и свободного места…"
        case .countdown(let n): return "Начало через \(n)…"
        case .starting: return settings.recording.includeAudio ? "Ожидание камеры и микрофона…" : "Ожидание первого кадра…"
        case .recording:
            if !workspace.showPrompter || !hasScript || scriptFitsViewport || !settings.autoScroll { return "Идёт запись" }
            if textFinished { return "Текст закончился · запись идёт" }
            return playing ? "Идёт запись" : "Текст на паузе · запись идёт"
        case .finishing:
            if let progress = audioProcessingProgress { return "Обрабатываем звук… \(Int(progress * 100))%" }
            return "Завершение и проверка MP4…"
        }
    }
    var estimatedSize: String { Self.sizeString(settings.recording.quality.estimatedBytes(minutes: 30)) }
    var recordingResolution: CGSize? {
        guard connected, !connecting, sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        return CropGeometry(source: sourceSize, options: settings.recording).output
    }
    var recordingResolutionLabel: String {
        guard let size = recordingResolution else { return connecting || connected ? "Определяется…" : "Камера выключена" }
        let pixels = "\(Int(size.width)) × \(Int(size.height))"
        switch (Int(min(size.width, size.height)), Int(max(size.width, size.height))) {
        case (1080, 1920): return "\(pixels) · Full HD (1080p)"
        case (720, 1280): return "\(pixels) · HD (720p)"
        default: return "\(pixels) пикс."
        }
    }
    var scriptDuration: String { Self.timeString(Double(wordCount) / max(1, settings.speed) * 60) }
    var scriptSummary: String { "\(ScriptText.wordCountLabel(wordCount)) · ≈ \(scriptDuration)" }
    var scriptProgress: Double { progress(at: scrollOffset) }
    private func progress(at offset: Double) -> Double {
        guard hasScript, !scriptFitsViewport else { return 0 }
        if textFinished { return 1 }
        return min(1, max(0, offset / max(1, textHeight - settings.layout.fontSize * 1.4)))
    }
    var scriptPositionLabel: String {
        if scriptFitsViewport { return "Весь текст виден" }
        if !settings.autoScroll { return "Вручную · \(Int(scriptProgress * 100))%" }
        if textFinished { return "Текст прочитан" }
        if scrollOffset < 1 && !playing { return "В начале" }
        return "\(playing ? "Прокрутка" : "Пауза") · \(Int(scriptProgress * 100))%"
    }
    var cameraName: String { cameras.first(where: { $0.id == settings.cameraID })?.name ?? "Камера не найдена" }
    var microphoneName: String {
        guard settings.recording.includeAudio else { return "Запись без звука" }
        return microphones.first(where: { $0.id == settings.microphoneID })?.name ?? "Микрофон не найден"
    }
    var recordingHint: String {
        switch phase {
        case .idle:
            if connecting { return "Дождитесь изображения с камеры." }
            if !connected { return "Сначала проверьте кадр и звук." }
            let start = settings.countdown == 0 ? "Без отсчёта" : "Отсчёт \(settings.countdown) с"
            guard workspace.showPrompter && hasScript else { return "\(start) · запись без суфлёра" }
            if !settings.autoScroll && !scriptFitsViewport { return "\(start) · текст останется на месте" }
            return scriptFitsViewport ? "\(start) · текст останется неподвижным" : "\(start) · текст начнётся с начала"
        case .preparing: return "Проверяем, что видео можно сохранить."
        case .countdown: return "Приготовьтесь. Esc — отменить."
        case .starting: return "Запись начнётся с первого кадра."
        case .recording:
            guard workspace.showPrompter && hasScript else { return "Нажмите «Стоп и сохранить», когда закончите." }
            if !settings.autoScroll && !scriptFitsViewport { return "Листайте текст колёсиком или трекпадом." }
            return scriptFitsViewport ? "Весь текст виден — прокрутка не нужна." : "Пауза текста не останавливает видео."
        case .finishing: return audioProcessingProgress == nil ? "Дождитесь сообщения о сохранении." : "Выравниваем громкость голоса. Дождитесь готового файла."
        }
    }
    var primaryTitle: String {
        switch phase {
        case .idle: return connecting ? "Подключение…" : (connected ? (lastFile == nil ? "Записать" : "Записать ещё") : "Включить камеру")
        case .preparing: return "Проверка папки…"
        case .countdown: return "Отменить отсчёт"
        case .starting: return "Остановить"
        case .recording: return "Стоп и сохранить"
        case .finishing: return "Сохраняем…"
        }
    }
    var primaryDisabled: Bool { connecting || phase == .preparing || phase == .finishing || recoveringID != nil }
    var canControlPrompter: Bool { hasScript && sheet == nil && recoveringID == nil && (phase == .idle || phase == .recording) }
    var canScrollPrompter: Bool { canControlPrompter && !scriptFitsViewport }
    var canPlayPrompter: Bool { settings.autoScroll && canScrollPrompter }
    var prompterTitle: String {
        if scriptFitsViewport { return "Весь текст виден" }
        if !settings.autoScroll { return "Автопрокрутка выключена" }
        if playing { return "Пауза текста" }
        if textFinished { return "Текст сначала" }
        if scrollOffset >= 1 { return "Продолжить текст" }
        return phase == .recording ? "Прокрутка текста" : "Репетиция без записи"
    }
    func present(_ value: AppSheet) {
        guard !phase.busy, recoveringID == nil else { return }
        playing = false
        appearanceOpen = false
        if value == .recovery { scanRecovery() }
        onShowControls?()
        sheet = value
    }
    func performPrimaryAction() {
        guard !primaryDisabled, sheet == nil, errorMessage == nil else { return }
        if phase == .idle && !connected { setPreviewVisible(true); connect() }
        else { toggleRecording() }
    }
    func resetPrompter() { playing = false; scrollOffset = 0; textFinished = false }
    private func updateScriptMetrics() {
        wordCount = ScriptText.wordCount(settings.script)
        hasScript = !settings.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func arrangeWindows() { onArrangeWindows?() }
    func setPrompterVisible(_ visible: Bool) { workspace.showPrompter = visible }
    func setPreviewVisible(_ visible: Bool) { workspace.showPreview = visible }
    func rotateCamera() {
        guard !phase.busy else { return }
        settings.recording.rotation = settings.recording.rotation.next
    }
    func mirrorCamera() {
        guard !phase.busy else { return }
        settings.recording.mirrorOutput.toggle()
    }
    func selectAspect(_ aspect: VideoAspect) {
        guard !phase.busy, aspect != settings.recording.aspect else { return }
        let profile = settings.cameraProfiles?[settings.cameraID] ?? CameraProfile()
        var options = settings.recording
        profile.apply(aspect, to: &options)
        settings.recording = options
    }
    func selectCamera(_ id: String) {
        guard !phase.busy, id != settings.cameraID else { return }
        var updated = settings
        updated.rememberCurrentCamera()
        let profile = updated.cameraProfiles?[id]
            ?? CameraProfile(updated.cameraID.isEmpty ? updated.recording : RecordingOptions())
        updated.cameraID = id
        profile.apply(profile.selectedAspect, to: &updated.recording)
        updated.rememberCurrentCamera()
        settings = updated
        deviceChanged()
    }
    static func sizeString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
    static func timeString(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
    }
    func refreshDevices() {
        cameras = engine.availableCameras
        microphones = engine.availableMicrophones
        if !cameras.contains(where: { $0.id == settings.cameraID }) { selectCamera(cameras.first?.id ?? "") }
        if !microphones.contains(where: { $0.id == settings.microphoneID }) { settings.microphoneID = microphones.first?.id ?? "" }
    }
    func connect() {
        guard !phase.busy, !connecting else { return }
        intentionallyDisconnected = false
        connecting = true
        connectionTask?.cancel()
        connectionTask = Task {
            connectionStatus = AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined
                ? "Разрешите доступ к камере в запросе macOS" : "Подключаем камеру…"
            let cameraAllowed = await authorizeMedia(.video)
            guard !Task.isCancelled else { return }
            guard cameraAllowed else {
                connecting = false
                permissionHelp = true
                errorMessage = "Разрешите SimpleRec доступ к камере в «Системные настройки → Конфиденциальность и безопасность → Камера»."
                return
            }
            if settings.recording.includeAudio {
                connectionStatus = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
                    ? "Разрешите доступ к микрофону в запросе macOS" : "Подключаем камеру…"
                let audioAllowed = await authorizeMedia(.audio)
                guard !Task.isCancelled else { return }
                if !audioAllowed {
                    connecting = false
                    permissionHelp = true
                    errorMessage = "Разрешите доступ к микрофону в системных настройках. Для записи без звука выключите «Записывать звук»."
                    return
                }
            }
            connectionStatus = "Подключаем камеру…"
            refreshDevices()
            // Authorization can take time. This request uses the current selections.
            needsReconnect = false
            engine.connect(cameraID: settings.cameraID, microphoneID: settings.microphoneID, options: settings.recording)
        }
    }
    private static func authorize(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }
    func deviceChanged() {
        guard !phase.busy else { return }
        if connecting { needsReconnect = true }
        else if connected { connect() }
    }
    func disconnect() {
        guard !phase.busy else { return }
        connectionTask?.cancel(); connectionTask = nil
        intentionallyDisconnected = true
        connecting = false
        needsReconnect = false
        engine.disconnect(); connected = false; audioMeter.update(level: 0); sourceSize = .zero; outputSize = .zero
        notice = "Камера выключена."
    }
    func toggleRecording() {
        switch phase {
        case .recording, .starting: playing = false; phase = .finishing; engine.stop()
        case .countdown: cancelCountdown()
        case .idle: beginRecording()
        default: break
        }
    }
    private func beginRecording() {
        guard sheet == nil, recoveringID == nil else { return }
        guard connected else { errorMessage = "Сначала включите камеру и проверьте кадр."; return }
        guard !connecting else { return }
        phase = .preparing
        playing = false
        let target = folder
        let options = settings.recording
        let countdown = settings.countdown
        let requestID = UUID()
        preparationID = requestID
        countdownTask = Task {
            do { try await prepareFolder(target) }
            catch {
                guard !Task.isCancelled, preparationID == requestID else { return }
                preparationID = nil; phase = .idle; errorMessage = error.localizedDescription
                return
            }
            guard !Task.isCancelled, preparationID == requestID else { return }
            if settings.autoScroll { resetPrompter() }
            beginActivity()
            for remaining in stride(from: countdown, through: 1, by: -1) {
                phase = .countdown(remaining)
                do { try await countdownDelay() }
                catch { return }
                guard !Task.isCancelled, preparationID == requestID else { return }
            }
            guard !Task.isCancelled, preparationID == requestID else { return }
            guard connected else {
                cancelPreparation(); phase = .idle; endActivity()
                errorMessage = "Камера отключена. Включите её перед новой записью."
                return
            }
            preparationID = nil
            seconds = 0; bytes = 0; droppedFrames = 0
            phase = .starting
            engine.start(folder: target, options: options)
        }
    }
    func cancelCountdown() {
        switch phase {
        case .preparing, .countdown: break
        default: return
        }
        cancelPreparation()
        phase = .idle; endActivity(); notice = connected ? "Готово к записи" : "Камера выключена"
    }
    private func cancelPreparation() {
        preparationID = nil
        countdownTask?.cancel(); countdownTask = nil
    }
    func togglePrompter() {
        guard canPlayPrompter else { return }
        if textFinished { scrollOffset = 0; textFinished = false }
        playing.toggle()
        if playing { setPrompterVisible(true) }
    }
    func rewindParagraph(forward: Bool = false) {
        guard canScrollPrompter else { return }
        textFinished = false
        if forward { scrollOffset = paragraphOffsets.first(where: { $0 > scrollOffset + 8 }) ?? max(0, textHeight - settings.layout.fontSize * 1.4) }
        else { scrollOffset = paragraphOffsets.last(where: { $0 < scrollOffset - 8 }) ?? 0 }
    }
    func manualScroll(_ delta: Double) {
        guard canScrollPrompter else { return }
        playing = false; textFinished = false
        scrollOffset = max(0, min(max(0, textHeight - settings.layout.fontSize * 1.4), scrollOffset + delta))
    }
    func setMetrics(height: Double, viewportHeight: Double, paragraphs: [Double]) {
        textHeight = height
        paragraphOffsets = paragraphs
        scriptFitsViewport = hasScript && viewportHeight > 0 && height <= viewportHeight
        if scriptFitsViewport {
            resetPrompter()
            return
        }
        let maximum = max(0, height - settings.layout.fontSize * 1.4)
        scrollOffset = textFinished ? maximum : min(scrollOffset, maximum)
    }
    func chooseFolder() {
        guard !phase.busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.prompt = "Сохранять сюда"
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scopedFolder?.stopAccessingSecurityScopedResource()
        settings.folderPath = url.path
        settings.folderBookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        scopedFolder = url.startAccessingSecurityScopedResource() ? url : nil
        scanRecovery()
    }
    func revealFolder() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { errorMessage = "Не удалось открыть папку: \(error.localizedDescription)" }
    }
    func revealRecording() {
        guard let lastFile else { return }
        guard FileManager.default.fileExists(atPath: lastFile.path) else {
            errorMessage = "Файл перемещён или удалён. Проверьте папку сохранения."; return
        }
        NSWorkspace.shared.activateFileViewerSelecting([lastFile])
    }
    func openRecording() {
        guard let lastFile else { return }
        guard FileManager.default.fileExists(atPath: lastFile.path) else {
            errorMessage = "Файл перемещён или удалён. Проверьте папку сохранения."; return
        }
        if !NSWorkspace.shared.open(lastFile) {
            errorMessage = "Не удалось открыть видео. Найдите его в Finder и выберите видеоплеер."
        }
    }
    func importScript() {
        guard !phase.busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { settings.script = try String(contentsOf: url, encoding: .utf8); scrollOffset = 0 }
        catch { errorMessage = "Не удалось прочитать UTF-8 текст: \(error.localizedDescription)" }
    }
    func saveScript() {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.plainText]; panel.nameFieldStringValue = "Сценарий.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try settings.script.write(to: url, atomically: true, encoding: .utf8) }
        catch { errorMessage = error.localizedDescription }
    }
    func scanRecovery(isPeriodic: Bool = false) {
        guard !phase.busy, !isPeriodic || folderScanTask == nil else { return }
        let target = folder, scanID = UUID()
        if lastRecoveryFolder != target { recoveries = []; recoveryScanError = nil; freeBytes = 0; lastRecoveryFolder = target }
        folderScanID = scanID
        folderScanTask?.cancel()
        scanningRecovery = true
        folderScanTask = Task {
            let result = await Task.detached(priority: .utility) {
                Result { (try RecordingRecovery.scan(in: target), FileSpace.available(at: target)) }
            }.value
            guard !Task.isCancelled, folderScanID == scanID else { return }
            folderScanTask = nil; scanningRecovery = false
            guard folder == target, !phase.busy else { return }
            switch result {
            case .success(let (items, space)):
                recoveryScanError = nil; recoveries = items; freeBytes = space
            case .failure(let error):
                recoveryScanError = error.localizedDescription; recoveries = []; freeBytes = 0
            }
        }
    }
    func recover(_ item: RecoverableRecording) {
        guard !phase.busy, recoveringID == nil else { return }
        recoveringID = item.id
        audioProcessingProgress = nil
        Task { [self] in
            do {
                let result = try await RecordingRecovery.recover(item) { [weak self] progress in
                    Task { @MainActor in
                        guard self?.recoveringID == item.id else { return }
                        self?.audioProcessingProgress = progress
                    }
                }
                lastFile = result.url; fileName = result.url.lastPathComponent; bytes = result.bytes; seconds = result.duration
                savedFileMessage = result.audioProcessingWarning == nil ? "Запись восстановлена" : "Запись восстановлена с исходным звуком"
                savedFileWasInterrupted = false
                savedFileDetails = "\(Self.timeString(result.duration)) · \(Self.sizeString(result.bytes))"
                if result.voiceProcessed { savedFileDetails += " · Звук выровнен" }
                savedAudioWarning = result.audioProcessingWarning
                notice = connected ? "Камера готова к записи" : "Камера выключена"; scanRecovery()
            } catch { errorMessage = error.localizedDescription }
            recoveringID = nil
            audioProcessingProgress = nil
        }
    }
    func flushSettings() {
        persistence?.cancel()
        persistSettings()
    }
    private func persistSettings() {
        var saved = settings
        saved.layouts[layoutKey] = saved.layout
        guard let data = try? JSONEncoder().encode(saved) else { return }
        if let previous = preferences.data(forKey: "settings.v1"),
           (try? JSONDecoder().decode(AppSettings.self, from: previous)) != nil {
            preferences.set(previous, forKey: "settings.backup")
        }
        preferences.set(data, forKey: "settings.v1")
    }
    private func scheduleSave() {
        persistence?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.persistSettings()
        }
        persistence = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: task)
    }
    private func handle(_ event: CaptureEvent) {
        switch event {
        case .connected:
            guard !intentionallyDisconnected else { engine.disconnect(); return }
            let snapshot = engine.readSnapshot()
            sourceSize = snapshot.sourceSize; outputSize = snapshot.outputSize
            connecting = false; connected = true; notice = "Можно записывать"
            if needsReconnect { needsReconnect = false; connect() }
        case .started(let name):
            // Stop can already be queued while the first-frame notification is in flight.
            guard phase != .finishing else { return }
            audioProcessingProgress = nil
            fileName = name; phase = .recording
            playing = workspace.showPrompter && canPlayPrompter
        case .finishing(let warning):
            audioProcessingProgress = nil
            cancelPreparation(); phase = .finishing; playing = false; if let warning { notice = warning }
        case .audioProcessing(let progress):
            guard phase == .finishing else { return }
            audioProcessingProgress = min(1, max(0, progress))
        case .saved(let result, let warning):
            cancelPreparation()
            audioProcessingProgress = nil
            phase = .idle; endActivity()
            playing = false
            if settings.autoScroll { resetPrompter() }
            lastFile = result.url; fileName = result.url.lastPathComponent; seconds = result.duration; bytes = result.bytes
            savedFileMessage = warning == nil ? "Видео сохранено" : "Сохранена часть записи"
            if warning == nil && result.audioProcessingWarning != nil { savedFileMessage = "Видео сохранено с исходным звуком" }
            savedFileWasInterrupted = warning != nil
            savedAudioWarning = result.audioProcessingWarning
            savedFileDetails = "\(Self.timeString(result.duration)) · \(Self.sizeString(result.bytes))"
            if result.voiceProcessed { savedFileDetails += " · Звук выровнен" }
            notice = connected ? "Камера готова к записи" : "Камера выключена"
            if let warning { errorMessage = warning }
            scanRecovery(); onSafeToQuit?(true)
        case .failed(let message):
            cancelPreparation()
            audioProcessingProgress = nil
            connectionTask?.cancel(); connectionTask = nil
            phase = .idle; playing = false; connecting = false; needsReconnect = false; endActivity()
            connected = !intentionallyDisconnected && engine.readSnapshot().connected
            errorMessage = message; notice = connected ? "Камера готова к записи" : "Камера выключена"
            scanRecovery()
            // Termination is cancelled by the delegate on failure; partial data remains.
            onSafeToQuit?(false)
        }
    }
    private func updateTimer() {
        guard updatesEnabled else { return }
        let interval: TimeInterval?
        if playing || (connected && settings.recording.includeAudio) { interval = 1.0 / 30 }
        else if connected || phase == .recording { interval = 1 }
        else { interval = nil }
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = nil
        guard let interval else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        let tick = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.tick()
            }
        }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let delta = min(0.1, now - lastTick)
        lastTick = now
        if connected || phase == .recording { updateCaptureMetrics() }
        advancePrompter(by: delta)
    }

    private func updateCaptureMetrics() {
        let snapshot = engine.readSnapshot()
        if !connecting && !intentionallyDisconnected && connected != snapshot.connected { connected = snapshot.connected }
        if snapshot.revision != revision {
            revision = snapshot.revision
            outputSize = snapshot.outputSize; sourceSize = snapshot.sourceSize
        }
        audioMeter.update(level: settings.recording.includeAudio ? snapshot.audioLevel : 0)
        if phase == .recording {
            seconds = snapshot.seconds
            if bytes != snapshot.bytes { bytes = snapshot.bytes }
            if droppedFrames != snapshot.droppedFrames { droppedFrames = snapshot.droppedFrames }
            if freeBytes != snapshot.freeBytes { freeBytes = snapshot.freeBytes }
        }
    }
    func advancePrompter(by delta: Double) {
        guard playing else { return }
        if scriptFitsViewport { resetPrompter(); return }
        if phase != .recording || seconds > 0.5 {
            let words = max(1, wordCount)
            let maximum = max(0, textHeight - settings.layout.fontSize * 1.4)
            scrollOffset = min(maximum, scrollOffset + delta * settings.speed / 60 * textHeight / Double(words))
            if scrollOffset >= maximum { playing = false; textFinished = true }
        }
    }
    private func beginActivity() {
        if activity == nil { activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Запись видео и чтение суфлёра") }
    }
    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
    }
    private func installKeyboard() {
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.sheet == nil, !self.appearanceOpen,
                  self.errorMessage == nil, NSApp.modalWindow == nil,
                  ["simplerec-main", "simplerec-prompter", "simplerec-preview"].contains(NSApp.keyWindow?.identifier?.rawValue ?? ""),
                  NSApp.keyWindow?.attachedSheet == nil else { return event }
            if let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable { return event }
            let command = event.modifierFlags.contains(.command)
            // Let native controls consume Space/arrows, but retain recording shortcuts.
            if !command && NSApp.keyWindow?.firstResponder is NSControl { return event }
            let plain = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            switch event.keyCode {
            case 36 where command:
                if !event.isARepeat { self.performPrimaryAction() }
            case 49 where plain:
                if !event.isARepeat { self.togglePrompter() }
            case 123 where plain && self.settings.autoScroll: self.settings.speed = max(40, self.settings.speed - 5)
            case 124 where plain && self.settings.autoScroll: self.settings.speed = min(260, self.settings.speed + 5)
            case 126 where plain: self.rewindParagraph()
            case 125 where plain: self.rewindParagraph(forward: true)
            case 53:
                if case .countdown = self.phase { self.cancelCountdown() }
                else { return event }
            case 35 where command && event.modifierFlags.contains(.shift): self.workspace.showPreview.toggle()
            case 17 where command && event.modifierFlags.contains(.shift): self.workspace.showPrompter.toggle()
            case 13 where command:
                switch NSApp.keyWindow?.identifier?.rawValue {
                case "simplerec-prompter": self.setPrompterVisible(false)
                case "simplerec-preview": self.setPreviewVisible(false)
                default: return event
                }
            default: return event
            }
            return nil
        }
    }
}
