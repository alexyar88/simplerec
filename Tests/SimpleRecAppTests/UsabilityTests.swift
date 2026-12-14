import XCTest
import AVFoundation
import AppKit
import SwiftUI
@testable import SimpleRecCore
@testable import SimpleRec

final class MemoryPreferences: UserDefaults {
    private var values: [String: Any] = [:]
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

final class FakeCapture: CaptureDriving {
    @MainActor var onEvent: ((CaptureEvent) -> Void)?
    var previewSession: AVCaptureSession?
    var availableCameras = [CaptureDeviceChoice(id: "camera-a", name: "Camera A"), .init(id: "camera-b", name: "Camera B")]
    var availableMicrophones = [CaptureDeviceChoice(id: "mic-a", name: "Microphone")]
    var connections: [String] = []
    var connectionOptions: [RecordingOptions] = []
    var updatedOptions: [RecordingOptions] = []
    var startedOptions: RecordingOptions?
    var onStart: (() -> Void)?
    var starts = 0
    var stops = 0
    var snapshot = CaptureSnapshot()
    func readSnapshot() -> CaptureSnapshot { snapshot }
    func updateOptions(_ value: RecordingOptions) { updatedOptions.append(value) }
    func connect(cameraID: String, microphoneID: String, options: RecordingOptions) {
        connections.append(cameraID); connectionOptions.append(options)
    }
    func disconnect() { snapshot.connected = false }
    func start(folder: URL, options: RecordingOptions) { starts += 1; startedOptions = options; onStart?() }
    func stop() { stops += 1 }
    @MainActor func emit(_ event: CaptureEvent) {
        if case .connected = event { snapshot.connected = true }
        onEvent?(event)
    }
}

final class UsabilityTests: XCTestCase {
    @MainActor private func makeModel(_ capture: FakeCapture = FakeCapture(), preferences: UserDefaults = MemoryPreferences()) -> AppModel {
        AppModel(engine: capture, preferences: preferences, runUpdates: false, authorizeMedia: { _ in true })
    }

    @MainActor func testFittingScriptStaysStillDuringRecordingAndKeyboardNavigation() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.settings.script = "Первый тезис.\nВторой тезис."
        model.setMetrics(height: 100, viewportHeight: 100, paragraphs: [0, 50])
        XCTAssertTrue(model.scriptFitsViewport)
        model.togglePrompter()
        XCTAssertFalse(model.playing)
        capture.emit(.started("notes.mp4"))
        model.seconds = 1
        model.advancePrompter(by: 1)
        model.togglePrompter()
        model.manualScroll(80)
        model.rewindParagraph(forward: true)
        XCTAssertEqual(model.scrollOffset, 0)
        XCTAssertFalse(model.playing)
        XCTAssertFalse(model.textFinished)
        XCTAssertEqual(model.status, "Идёт запись")
        XCTAssertEqual(capture.stops, 0)
    }

    @MainActor func testManualScrollingPreservesPositionAcrossRecording() async {
        let capture = FakeCapture(), preferences = MemoryPreferences()
        let model = makeModel(capture, preferences: preferences)
        model.settings.script = "Первый абзац.\nВторой абзац."
        model.setMetrics(height: 600, viewportHeight: 200, paragraphs: [0, 300])
        model.togglePrompter()
        XCTAssertTrue(model.playing)
        model.settings.autoScroll = false
        XCTAssertFalse(model.playing)
        model.manualScroll(120)
        model.settings.countdown = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.settings.folderPath = folder.path
        defer { try? FileManager.default.removeItem(at: folder) }
        capture.emit(.connected)
        let started = expectation(description: "Recording started")
        capture.onStart = { started.fulfill() }
        model.performPrimaryAction()
        await fulfillment(of: [started], timeout: 5)
        capture.emit(.started("manual.mp4"))
        XCTAssertFalse(model.playing)
        model.togglePrompter()
        model.advancePrompter(by: 1)
        XCTAssertEqual(model.scrollOffset, 120)
        model.rewindParagraph(forward: true)
        XCTAssertEqual(model.scrollOffset, 300)
        model.manualScroll(-50)
        model.advancePrompter(by: 1)
        XCTAssertEqual(model.scrollOffset, 250)
        XCTAssertEqual(model.status, "Идёт запись")
        let file = folder.appendingPathComponent("manual.mp4")
        capture.emit(.saved(RecordingResult(url: file, duration: 10, bytes: 1000, size: .zero), warning: nil))
        XCTAssertEqual(model.scrollOffset, 250)
        model.flushSettings()
        XCTAssertFalse(makeModel(preferences: preferences).settings.autoScroll)
        model.settings.autoScroll = true
        model.togglePrompter()
        model.advancePrompter(by: 1)
        XCTAssertGreaterThan(model.scrollOffset, 250)
    }

    @MainActor func testEnlargingWindowStopsScrollingAndShowsWholeTextWithoutStoppingVideo() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.settings.script = "Первый абзац.\nВторой абзац."
        model.setMetrics(height: 600, viewportHeight: 200, paragraphs: [0, 300])
        capture.emit(.started("long-script.mp4"))
        model.seconds = 1
        model.advancePrompter(by: 0.1)
        XCTAssertGreaterThan(model.scrollOffset, 0)
        model.setMetrics(height: 600, viewportHeight: 640, paragraphs: [0, 300])
        model.advancePrompter(by: 1)
        XCTAssertEqual(model.scrollOffset, 0)
        XCTAssertFalse(model.playing)
        XCTAssertFalse(model.textFinished)
        XCTAssertEqual(model.phase, .recording)
        XCTAssertEqual(capture.stops, 0)
        model.setMetrics(height: 600, viewportHeight: 200, paragraphs: [0, 300])
        model.advancePrompter(by: 1)
        XCTAssertFalse(model.playing, "Shrinking the window must not unexpectedly resume scrolling")
        model.togglePrompter()
        model.advancePrompter(by: 0.1)
        XCTAssertTrue(model.playing)
        XCTAssertGreaterThan(model.scrollOffset, 0)
    }

    @MainActor func testFontAndScriptChangesRecomputeFitWithoutUsingOldMetrics() async {
        let model = makeModel()
        model.settings.script = "Тезисы для записи"
        model.setMetrics(height: 500, viewportHeight: 300, paragraphs: [0])
        model.togglePrompter()
        XCTAssertTrue(model.playing)
        model.settings.layout.fontSize = 14
        model.setMetrics(height: 160, viewportHeight: 300, paragraphs: [0])
        XCTAssertTrue(model.scriptFitsViewport)
        XCTAssertFalse(model.playing)
        model.settings.script = "Новый длинный сценарий"
        XCTAssertFalse(model.scriptFitsViewport, "New text needs its own layout measurements")
        model.setMetrics(height: 800, viewportHeight: 300, paragraphs: [0])
        model.togglePrompter()
        XCTAssertTrue(model.playing)
        model.setMetrics(height: 800, viewportHeight: 900, paragraphs: [0])
        XCTAssertFalse(model.playing)
        model.settings.layout.fontSize = 64
        XCTAssertFalse(model.scriptFitsViewport, "A different font size needs new measurements")
    }

    @MainActor func testPromptTextViewReportsHeightOnlyResizeAndActualTextLayout() async {
        let model = makeModel()
        model.settings.script = "Первый тезис\nВторой тезис\nТретий тезис"
        let view = PromptTextView(frame: CGRect(x: 0, y: 0, width: 400, height: 30))
        var latestHeight = 0.0
        var latestViewportHeight = 0.0
        view.onMetrics = { height, viewportHeight, paragraphs in
            latestHeight = height; latestViewportHeight = viewportHeight
            model.setMetrics(height: height, viewportHeight: viewportHeight, paragraphs: paragraphs)
        }
        view.configure(text: model.settings.script, size: 24, offset: 0)
        XCTAssertGreaterThan(latestHeight, 30)
        XCTAssertFalse(model.scriptFitsViewport)
        model.togglePrompter()
        XCTAssertTrue(model.playing)
        let measuredHeight = latestHeight
        view.setFrameSize(CGSize(width: 400, height: measuredHeight + 20))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(latestViewportHeight, measuredHeight + 20, accuracy: 0.5)
        XCTAssertEqual(latestHeight, measuredHeight, accuracy: 0.5)
        XCTAssertTrue(model.scriptFitsViewport)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.scrollOffset, 0)
    }

    @MainActor func testResolutionReflectsCropAndRotationButNotCompression() async {
        let capture = FakeCapture(), model = makeModel(capture)
        capture.snapshot.sourceSize = CGSize(width: 1920, height: 1080)
        capture.emit(.connected)
        model.selectAspect(.landscape)
        for quality in VideoQuality.allCases {
            model.settings.recording.quality = quality
            XCTAssertEqual(model.recordingResolution, CGSize(width: 1920, height: 1080))
            XCTAssertTrue(model.recordingResolutionLabel.contains("1080p"))
        }
        model.selectAspect(.portrait)
        XCTAssertEqual(model.recordingResolution, CGSize(width: 594, height: 1056))
        XCTAssertFalse(model.recordingResolutionLabel.contains("1080p"), "A cropped frame must not be labelled Full HD")
        model.rotateCamera()
        XCTAssertEqual(model.recordingResolution, CGSize(width: 1080, height: 1920))
        XCTAssertTrue(model.recordingResolutionLabel.contains("1080p"))
        model.settings.recording.zoom = 1.5
        XCTAssertEqual(model.recordingResolution, CGSize(width: 720, height: 1280))
        XCTAssertTrue(model.recordingResolutionLabel.contains("720p"))
        model.disconnect()
        XCTAssertNil(model.recordingResolution, "Do not show an old camera's dimensions when disconnected")
    }

    @MainActor func testResolutionWaitsForNewCameraFrames() async {
        let capture = FakeCapture(), model = makeModel(capture)
        capture.snapshot.sourceSize = CGSize(width: 1920, height: 1080)
        capture.emit(.connected)
        XCTAssertNotNil(model.recordingResolution)
        model.selectCamera("camera-b")
        XCTAssertNil(model.recordingResolution, "Reconnection must hide stale dimensions")
        for _ in 0..<10 { await Task.yield() }
        capture.snapshot.sourceSize = .zero
        capture.snapshot.outputSize = .zero
        capture.emit(.connected)
        XCTAssertNil(model.recordingResolution, "A running session may not have delivered its first frame yet")
    }

    @MainActor func testFirstPrimaryActionOnlyConnectsCamera() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.setPreviewVisible(false)
        XCTAssertEqual(model.primaryTitle, "Включить камеру")
        model.performPrimaryAction()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(capture.connections, ["camera-a"])
        XCTAssertEqual(capture.starts, 0, "Connecting must never silently start a recording")
        XCTAssertTrue(model.workspace.showPreview, "Camera preparation must reveal the frame to check")
        capture.emit(.connected)
        XCTAssertEqual(model.primaryTitle, "Записать")
        XCTAssertEqual(model.phase, .idle)
    }

    @MainActor func testRehearsalRevealsHiddenTextWithoutRecording() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.settings.script = "Текст для репетиции"
        model.setPrompterVisible(false)
        model.togglePrompter()
        XCTAssertTrue(model.workspace.showPrompter)
        XCTAssertTrue(model.playing)
        XCTAssertEqual(capture.starts, 0)
        XCTAssertTrue(capture.connections.isEmpty)
        model.togglePrompter()
        XCTAssertFalse(model.playing)
        XCTAssertTrue(model.workspace.showPrompter)
    }

    @MainActor func testPrimaryActionCannotConnectCameraBehindEditor() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.present(.script)
        model.performPrimaryAction()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(model.connecting)
        XCTAssertTrue(capture.connections.isEmpty)
        XCTAssertEqual(capture.starts, 0)
    }

    @MainActor func testHidingRehearsalPausesAtTheCurrentLine() {
        let model = makeModel()
        model.settings.script = "Текст для репетиции"
        model.setMetrics(height: 1200, viewportHeight: 200, paragraphs: [0, 400, 800])
        model.togglePrompter()
        model.advancePrompter(by: 0.1)
        let position = model.scrollOffset
        XCTAssertGreaterThan(position, 0)
        model.workspace.showPrompter.toggle()
        model.advancePrompter(by: 1)
        model.setPrompterVisible(true)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.scrollOffset, position)
        model.togglePrompter()
        model.advancePrompter(by: 0.1)
        XCTAssertGreaterThan(model.scrollOffset, position)
    }

    @MainActor func testFloatingWindowsShowRecordingOnlyAfterFirstFrame() throws {
        let capture = FakeCapture(), model = makeModel(capture)
        model.workspace.previewOpacity = 0.15
        model.settings.script = "Текст для съёмки"

        func indicatorPixels(_ kind: OverlayKind, width: CGFloat) throws -> (waiting: Int, recording: Int) {
            let overlay = OverlayContent(model: model, kind: kind, onStart: { _ in },
                                         onChange: { _, _ in }, onEnd: {})
            // Render the SwiftUI badge separately. ImageRenderer substitutes colored
            // placeholders for the native camera, text and mouse-interaction views.
            let renderer = ImageRenderer(content: overlay.recordingIndicator.frame(width: width, height: 20))
            renderer.scale = 1
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            var waiting = 0, recording = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.8, color.redComponent > 0.7, color.blueComponent < 0.5 else { continue }
                    if color.greenComponent > 0.6 { waiting += 1 }
                    if color.greenComponent < 0.5 { recording += 1 }
                }
            }
            return (waiting, recording)
        }

        for (kind, width) in [(OverlayKind.prompter, CGFloat(240)), (.preview, 79), (.preview, 27)] {
            model.phase = .starting
            let waiting = try indicatorPixels(kind, width: width)
            XCTAssertGreaterThan(waiting.waiting, 0)
            XCTAssertEqual(waiting.recording, 0)
            capture.emit(.started("take.mp4"))
            XCTAssertGreaterThan(try indicatorPixels(kind, width: width).recording, 0)
            model.performPrimaryAction()
            XCTAssertEqual(try indicatorPixels(kind, width: width).recording, 0)
        }
    }

    @MainActor func testSavedVideoDoesNotMaskCurrentCameraStatusOrWarning() async {
        let capture = FakeCapture(), model = makeModel(capture)
        let file = URL(fileURLWithPath: "/tmp/saved-video.mp4")
        capture.emit(.connected)
        capture.emit(.saved(RecordingResult(url: file, duration: 10, bytes: 1000, size: .zero), warning: "Камера отключена"))
        XCTAssertEqual(model.savedFileMessage, "Сохранена часть записи")
        XCTAssertTrue(model.savedFileWasInterrupted)
        XCTAssertEqual(model.errorMessage, "Камера отключена")
        model.errorMessage = nil
        model.disconnect()
        XCTAssertEqual(model.status, "Камера выключена.")
        model.performPrimaryAction()
        XCTAssertTrue(model.connecting)
        XCTAssertEqual(model.status, model.connectionStatus)
        XCTAssertEqual(model.lastFile, file)
    }

    @MainActor func testNextRecordingKeepsPreviousFileAvailableAfterFailure() async {
        let capture = FakeCapture(), model = makeModel(capture)
        let previous = URL(fileURLWithPath: "/tmp/previous-video.mp4")
        model.lastFile = previous
        model.settings.countdown = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleRec-retain-test-\(UUID().uuidString)")
        model.settings.folderPath = folder.path
        defer { try? FileManager.default.removeItem(at: folder) }
        capture.emit(.connected)
        let started = expectation(description: "New recording started")
        capture.onStart = { started.fulfill() }
        model.performPrimaryAction()
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(model.lastFile, previous)
        capture.emit(.failed("Camera disconnected"))
        XCTAssertEqual(model.lastFile, previous)
        XCTAssertEqual(model.phase, .idle)
    }

    @MainActor func testCancelCountdownDoesNotStartRecordingOrLosePreviousFile() async {
        let capture = FakeCapture(), model = makeModel(capture)
        let previous = URL(fileURLWithPath: "/tmp/previous-video.mp4")
        model.lastFile = previous
        model.settings.countdown = 10
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleRec-countdown-test-\(UUID().uuidString)")
        model.settings.folderPath = folder.path
        defer { try? FileManager.default.removeItem(at: folder) }
        capture.emit(.connected)
        let countdown = expectation(description: "Countdown shown")
        let subscription = model.$phase.sink { if case .countdown = $0 { countdown.fulfill() } }
        defer { subscription.cancel() }
        model.performPrimaryAction()
        await fulfillment(of: [countdown], timeout: 5)
        model.performPrimaryAction()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(capture.starts, 0)
        XCTAssertEqual(model.lastFile, previous)
    }

    @MainActor func testDeviceSelectionReconnectsWithoutExtraButton() async {
        let capture = FakeCapture(), model = makeModel(capture)
        capture.emit(.connected)
        model.selectCamera("camera-b")
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(capture.connections, ["camera-b"])
        XCTAssertTrue(model.connecting)
        XCTAssertTrue(model.primaryDisabled)
        capture.emit(.connected)
        XCTAssertFalse(model.primaryDisabled)
    }

    @MainActor func testEditorPausesRehearsalAndBlocksRecording() async {
        let capture = FakeCapture(), model = makeModel(capture)
        capture.emit(.connected)
        model.settings.script = "Первый абзац.\n\nВторой абзац."
        model.togglePrompter()
        XCTAssertTrue(model.playing)
        model.present(.script)
        XCTAssertFalse(model.playing)
        model.toggleRecording()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(capture.starts, 0)
    }

    @MainActor func testPausingOrResettingTextDoesNotStopVideo() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.settings.script = "Сценарий для проверки."
        capture.emit(.started("example.mp4"))
        model.togglePrompter()
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.phase, .recording)
        model.scrollOffset = 100
        model.resetPrompter()
        XCTAssertEqual(model.scrollOffset, 0)
        XCTAssertEqual(capture.stops, 0)
        model.present(.settings)
        XCTAssertNil(model.sheet, "Capture settings must not change during recording")
    }

    @MainActor func testEmptyScriptNeverStartsPrompter() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.settings.script = " \n "
        model.togglePrompter()
        XCTAssertFalse(model.playing)
        capture.emit(.started("without-script.mp4"))
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.phase, .recording)
        XCTAssertEqual(model.status, "Идёт запись")
    }

    @MainActor func testFailedSaveCannotApproveQuitBecauseOfOlderFile() async {
        let capture = FakeCapture(), model = makeModel(capture)
        model.lastFile = URL(fileURLWithPath: "/tmp/previous-recording.mp4")
        var canQuit: Bool?
        model.onSafeToQuit = { canQuit = $0 }
        capture.emit(.failed("Disk disconnected"))
        XCTAssertEqual(canQuit, false)
    }

    @MainActor func testOldSettingsKeepScriptAndSizeAfterUpgrade() async throws {
        let preferences = MemoryPreferences()
        var original = AppSettings()
        original.script = "Мой текст.\n\n[Пауза] Продолжение."
        original.layout.fontSize = 48
        original.layout.moveTogether = true
        original.recording.aspect = .landscape
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        json["plannedMinutes"] = 40 // The retired field in version 1.0.
        var oldLayout = try XCTUnwrap(json["layout"] as? [String: Any])
        oldLayout.removeValue(forKey: "textAreaHeight")
        json["layout"] = oldLayout
        preferences.set(try JSONSerialization.data(withJSONObject: json), forKey: "settings.v1")
        let model = makeModel(preferences: preferences)
        XCTAssertEqual(model.settings.script, original.script)
        XCTAssertEqual(model.settings.layout.fontSize, 48)
        XCTAssertEqual(model.settings.recording.aspect, .landscape)
        XCTAssertFalse(model.settings.layout.moveTogether)
        XCTAssertEqual(model.wordCount, 3)
        XCTAssertNil(model.settings.layout.textAreaHeight)
        XCTAssertTrue(model.workspace.showPrompter)
        XCTAssertEqual(model.workspace.showPreview, original.layout.showPreview)
        XCTAssertNil(model.workspace.prompterFrame)
        model.flushSettings()
        let restored = makeModel(preferences: preferences)
        XCTAssertEqual(restored.settings.script, original.script)
    }

    func testDetachedWindowRestoresOntoRemainingScreen() {
        let screen = CGRect(x: 0, y: 30, width: 1440, height: 870)
        let lostMonitor = CGRect(x: -1800, y: 80, width: 520, height: 360)
        let restored = WindowPlacement.fitted(lostMonitor, screens: [screen], minimum: CGSize(width: 240, height: 120))
        XCTAssertTrue(screen.contains(restored))
        XCTAssertEqual(restored.size, lostMonitor.size)
        for ratio in [9.0 / 16, 16.0 / 9] {
            let large = CGRect(x: 1300, y: 800, width: 1800, height: 1600)
            let preview = WindowPlacement.fitted(large, screens: [screen], minimum: CGSize(width: 48 * ratio, height: 48), aspect: ratio)
            XCTAssertTrue(screen.insetBy(dx: -0.001, dy: -0.001).contains(preview))
            XCTAssertEqual(preview.width / preview.height, ratio, accuracy: 0.001)
        }
    }

    @MainActor func testHidingWindowsDoesNotInterruptRecordingOrLosePosition() async {
        let capture = FakeCapture(), preferences = MemoryPreferences()
        let model = makeModel(capture, preferences: preferences)
        model.settings.script = "Сценарий продолжается."
        model.workspace.prompterFrame = SavedWindowFrame(CGRect(x: 120, y: 300, width: 500, height: 400))
        model.workspace.prompterBackground = 0.3
        capture.emit(.started("example.mp4"))
        model.setPrompterVisible(false)
        model.setPreviewVisible(false)
        XCTAssertEqual(model.phase, .recording)
        XCTAssertEqual(capture.stops, 0)
        XCTAssertTrue(model.playing)
        model.flushSettings()
        let restored = makeModel(preferences: preferences)
        XCTAssertFalse(restored.workspace.showPrompter)
        XCTAssertFalse(restored.workspace.showPreview)
        XCTAssertEqual(restored.workspace.prompterFrame, model.workspace.prompterFrame)
        XCTAssertEqual(restored.workspace.prompterBackground, 0.3)
        restored.setPrompterVisible(true)
        XCTAssertEqual(restored.workspace.prompterFrame, model.workspace.prompterFrame)
    }

    @MainActor func testMouseDragUsesEventCoordinates() async throws {
        let view = FrameInteractionView(frame: CGRect(x: 0, y: 0, width: 400, height: 240))
        var changes = [CGSize](), starts = 0, ends = 0
        view.interaction = FrameInteraction(onStart: { _ in starts += 1 }, onChange: { _, delta in changes.append(delta) }, onEnd: { ends += 1 })
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, 200, 120))
        view.mouseDragged(with: try event(.leftMouseDragged, 201, 120))
        XCTAssertEqual(starts, 0, "A click or tiny hand movement must not move a window")
        view.mouseDragged(with: try event(.leftMouseDragged, 240, 90))
        view.mouseDragged(with: try event(.leftMouseDragged, 260, 80))
        view.mouseUp(with: try event(.leftMouseUp, 260, 80))
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(changes, [CGSize(width: 40, height: 30), CGSize(width: 60, height: 40)])
        XCTAssertEqual(ends, 1)
    }

    func testAllPreviewEdgesKeepAspectAndOppositeAnchor() {
        let bounds = CGRect(x: 8, y: 0, width: 804, height: 476)
        for aspect in VideoAspect.allCases {
            let start = CGRect(x: 300, y: 170, width: 80 * aspect.ratio, height: 80)
            for region in FrameRegion.allCases where region != .move {
                for delta in [CGSize(width: 2000, height: 2000), CGSize(width: -2000, height: -2000), CGSize(width: 32, height: -19)] {
                    let rect = FrameTransform.apply(start: start, delta: delta, region: region, bounds: bounds,
                        minimum: CGSize(width: 48 * aspect.ratio, height: 48),
                        maximum: CGSize(width: 360 * aspect.ratio, height: 360), aspect: aspect.ratio)
                    XCTAssertEqual(rect.width / rect.height, aspect.ratio, accuracy: 0.0001)
                    XCTAssertTrue(bounds.insetBy(dx: -0.001, dy: -0.001).contains(rect))
                    if region.horizontal < 0 { XCTAssertEqual(rect.maxX, start.maxX, accuracy: 0.001) }
                    if region.horizontal > 0 { XCTAssertEqual(rect.minX, start.minX, accuracy: 0.001) }
                    if region.vertical < 0 { XCTAssertEqual(rect.maxY, start.maxY, accuracy: 0.001) }
                    if region.vertical > 0 { XCTAssertEqual(rect.minY, start.minY, accuracy: 0.001) }
                }
            }
        }
    }

    func testTextEdgesResizeIndependentlyAndClamp() {
        let start = CGRect(x: 180, y: 100, width: 300, height: 180)
        let bounds = CGRect(x: 12, y: 0, width: 796, height: 376)
        for region in FrameRegion.allCases where region != .move {
            let rect = FrameTransform.apply(start: start, delta: CGSize(width: 2000, height: 2000), region: region,
                bounds: bounds, minimum: CGSize(width: 240, height: 120), maximum: bounds.size)
            XCTAssertTrue(bounds.contains(rect))
            if region.horizontal == 0 { XCTAssertEqual(rect.width, start.width); XCTAssertEqual(rect.minX, start.minX) }
            if region.vertical == 0 { XCTAssertEqual(rect.height, start.height); XCTAssertEqual(rect.minY, start.minY) }
            if region.horizontal < 0 { XCTAssertEqual(rect.maxX, start.maxX) }
            if region.vertical < 0 { XCTAssertEqual(rect.maxY, start.maxY) }
        }
    }

    func testDraggingBlockClampsPositionWithoutResizing() {
        let bounds = CGRect(x: 12, y: 0, width: 796, height: 376)
        let start = CGRect(x: 180, y: 100, width: 300, height: 180)
        for delta in [CGSize(width: 2000, height: 2000), CGSize(width: -2000, height: -2000)] {
            let rect = FrameTransform.apply(start: start, delta: delta, region: .move, bounds: bounds,
                minimum: CGSize(width: 240, height: 120), maximum: bounds.size)
            XCTAssertEqual(rect.size, start.size)
            XCTAssertTrue(bounds.contains(rect))
        }
    }

    func testPointerSelectsEdgesCornersAndBody() {
        let size = CGSize(width: 400, height: 240)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 10, y: 10), size: size), .topLeft)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 390, y: 10), size: size), .topRight)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 10, y: 230), size: size), .bottomLeft)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 390, y: 230), size: size), .bottomRight)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 200, y: 2), size: size), .top)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 200, y: 238), size: size), .bottom)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 2, y: 120), size: size), .left)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 398, y: 120), size: size), .right)
        XCTAssertEqual(FrameRegion.hit(at: CGPoint(x: 200, y: 120), size: size), .move)
    }

    func testPreviewUsesSameRotatedOffCenterCropBeforeAndAfterMirroring() {
        let source = CGSize(width: 1920, height: 1080)
        for aspect in VideoAspect.allCases {
            for rotation in CameraRotation.allCases {
                var options = RecordingOptions()
                options.aspect = aspect; options.rotation = rotation
                options.cropX = 0.2; options.cropY = 0.8; options.zoom = 1.8
                let geometry = CropGeometry(source: source, options: options)
                let crop = geometry.crop
                let viewport = CGSize(width: 180 * aspect.ratio, height: 180)
                for mirrored in [false, true] {
                    options.mirrorOutput = mirrored
                    let transform = PreviewFraming.transform(source: source, options: options, viewport: viewport)
                    for x in [0.0, 1.0] {
                        for y in [0.0, 1.0] {
                            let oriented = CGPoint(x: crop.minX + x * crop.width, y: crop.minY + y * crop.height)
                            let original = oriented.applying(geometry.sourceTransform.inverted())
                            let displayed = original.applying(transform)
                            XCTAssertEqual(displayed.x, (mirrored ? 1 - x : x) * viewport.width, accuracy: 0.0001)
                            XCTAssertEqual(displayed.y, y * viewport.height, accuracy: 0.0001)
                        }
                    }
                }
            }
        }
    }

    @MainActor func testCameraRotationCyclesPersistsAndCannotChangeDuringRecording() async {
        let capture = FakeCapture(), preferences = MemoryPreferences()
        let model = makeModel(capture, preferences: preferences)
        for expected in [CameraRotation.clockwise90, .halfTurn, .clockwise270, .none] {
            model.rotateCamera()
            XCTAssertEqual(model.settings.recording.rotation, expected)
        }
        model.rotateCamera()
        model.flushSettings()
        XCTAssertEqual(makeModel(preferences: preferences).settings.recording.rotation, .clockwise90)
        capture.emit(.started("rotation.mp4"))
        model.rotateCamera()
        XCTAssertEqual(model.settings.recording.rotation, .clockwise90)
        XCTAssertEqual(capture.stops, 0)
    }

    @MainActor func testCameraProfilesRestoreImageButKeepSharedSettings() async {
        let capture = FakeCapture(), preferences = MemoryPreferences()
        let model = makeModel(capture, preferences: preferences)
        model.rotateCamera(); model.mirrorCamera()
        model.settings.recording.cropX = 0.2
        model.settings.recording.cropY = 0.8
        model.settings.recording.zoom = 1.6
        let vertical = CameraSettings(model.settings.recording)
        model.selectAspect(.landscape)
        XCTAssertEqual(CameraSettings(model.settings.recording), CameraSettings())
        model.settings.recording.cropY = 0.3
        let horizontalA = CameraSettings(model.settings.recording)
        model.selectAspect(.portrait)
        XCTAssertEqual(CameraSettings(model.settings.recording), vertical)

        model.selectCamera("camera-b")
        XCTAssertEqual(CameraSettings(model.settings.recording), CameraSettings(), "A new camera must not inherit the other's rotation or crop")
        model.selectAspect(.landscape)
        model.settings.recording.cropX = 0.7
        let horizontal = CameraSettings(model.settings.recording)
        model.settings.recording.quality = .detailed
        model.settings.recording.includeAudio = false
        model.settings.script = "Мой сценарий"
        model.settings.countdown = 5

        model.selectCamera("camera-a")
        XCTAssertEqual(CameraSettings(model.settings.recording), vertical)
        XCTAssertEqual(capture.updatedOptions.last, model.settings.recording)
        XCTAssertEqual(model.settings.recording.quality, .detailed)
        XCTAssertFalse(model.settings.recording.includeAudio)
        XCTAssertEqual(model.settings.script, "Мой сценарий")
        XCTAssertEqual(model.settings.countdown, 5)
        model.flushSettings()

        let restored = makeModel(preferences: preferences)
        XCTAssertEqual(restored.settings.recording.aspect, .portrait)
        XCTAssertEqual(CameraSettings(restored.settings.recording), vertical)
        restored.selectAspect(.landscape)
        XCTAssertEqual(CameraSettings(restored.settings.recording), horizontalA)
        XCTAssertEqual(restored.settings.recording.quality, .detailed)
        XCTAssertFalse(restored.settings.recording.includeAudio)
        restored.selectCamera("camera-b")
        XCTAssertEqual(restored.settings.recording.aspect, .landscape)
        XCTAssertEqual(CameraSettings(restored.settings.recording), horizontal)
        restored.selectAspect(.portrait)
        XCTAssertEqual(CameraSettings(restored.settings.recording), CameraSettings())
        restored.selectCamera("camera-a")
        XCTAssertEqual(restored.settings.recording.aspect, .landscape)
        XCTAssertEqual(CameraSettings(restored.settings.recording), horizontalA)
        restored.selectAspect(.portrait)
        XCTAssertEqual(CameraSettings(restored.settings.recording), vertical)
    }

    @MainActor func testFlatCameraProfilesMigrateToEachCamerasSavedAspect() async {
        let preferences = MemoryPreferences()
        let json = """
        {"cameraID":"camera-a","cameraProfiles":{
          "camera-a":{"aspect":"landscape","rotation":180,"mirrored":false,"zoom":1.4,"cropX":0.2,"cropY":0.7},
          "camera-b":{"aspect":"portrait","rotation":90,"mirrored":true,"zoom":1.2,"cropX":0.4,"cropY":0.8}
        },"workspace":{"showPreview":false}}
        """
        preferences.set(Data(json.utf8), forKey: "settings.v1")
        let model = makeModel(preferences: preferences)
        XCTAssertEqual(model.settings.recording.aspect, .landscape)
        XCTAssertEqual(model.settings.recording.rotation, .halfTurn)
        XCTAssertEqual(model.settings.recording.zoom, 1.4)
        XCTAssertEqual(model.settings.recording.cropX, 0.2)
        XCTAssertEqual(model.settings.recording.cropY, 0.7)
        model.selectAspect(.portrait)
        XCTAssertEqual(CameraSettings(model.settings.recording), CameraSettings())
        model.flushSettings()

        let restored = makeModel(preferences: preferences)
        restored.selectCamera("camera-b")
        XCTAssertEqual(restored.settings.recording.aspect, .portrait)
        XCTAssertEqual(restored.settings.recording.rotation, .clockwise90)
        XCTAssertTrue(restored.settings.recording.mirrorOutput)
        XCTAssertEqual(restored.settings.recording.zoom, 1.2)
        restored.selectAspect(.landscape)
        XCTAssertEqual(CameraSettings(restored.settings.recording), CameraSettings())
        restored.selectCamera("camera-a")
        XCTAssertEqual(restored.settings.recording.aspect, .portrait)
        restored.selectAspect(.landscape)
        XCTAssertEqual(restored.settings.recording.rotation, .halfTurn)
    }

    @MainActor func testPreviewGridDefaultsOnAndPersistsAcrossCamerasAndLaunches() async {
        let capture = FakeCapture(), preferences = MemoryPreferences()
        preferences.set(Data(#"{"workspace":{"showPreview":false}}"#.utf8), forKey: "settings.v1")
        let model = makeModel(capture, preferences: preferences)
        XCTAssertTrue(model.workspace.showPreviewGrid)
        let updates = capture.updatedOptions.count
        model.workspace.showPreviewGrid = false
        XCTAssertEqual(capture.updatedOptions.count, updates)
        model.selectAspect(.landscape)
        model.selectCamera("camera-b")
        XCTAssertFalse(model.workspace.showPreviewGrid)
        model.flushSettings()
        XCTAssertFalse(makeModel(preferences: preferences).workspace.showPreviewGrid)
    }

    @MainActor func testPreviewGridLinesStayInsideFittedImage() async throws {
        let capture = FakeCapture(), model = makeModel(capture)
        capture.previewSession = AVCaptureSession()
        capture.emit(.connected)
        let preview = CameraImage(model: model).frame(width: 192, height: 192).background(.black)

        func render(grid: Bool) throws -> NSBitmapImageRep {
            model.workspace.showPreviewGrid = grid
            let renderer = ImageRenderer(content: preview)
            renderer.scale = 2
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }

        for aspect in VideoAspect.allCases {
            model.selectAspect(aspect)
            let plain = try render(grid: false)
            let grid = try render(grid: true)
            // At 2× scale the 16:9 image occupies 384×216 px, centered in a 384 px square.
            let frame = aspect == .landscape ? CGRect(x: 0, y: 84, width: 384, height: 216)
                                             : CGRect(x: 84, y: 0, width: 216, height: 384)
            func colorChanged(x: CGFloat, y: CGFloat) -> Bool {
                grid.colorAt(x: Int(x), y: Int(y)) != plain.colorAt(x: Int(x), y: Int(y))
            }
            for third in [CGFloat(1) / 3, CGFloat(2) / 3] {
                XCTAssertTrue(colorChanged(x: frame.minX + frame.width * third, y: frame.midY))
                XCTAssertTrue(colorChanged(x: frame.midX, y: frame.minY + frame.height * third))
                if aspect == .landscape {
                    XCTAssertFalse(colorChanged(x: frame.width * third, y: 10))
                } else {
                    XCTAssertFalse(colorChanged(x: 10, y: frame.height * third))
                }
            }
            XCTAssertFalse(colorChanged(x: frame.midX, y: frame.midY))
        }
    }

    @MainActor func testLegacyMirroringMigratesToVisibleImageOnlyOnce() async throws {
        for mirrored in [false, true] {
            let preferences = MemoryPreferences()
            var legacy = AppSettings()
            legacy.cameraID = "camera-a"
            legacy.mirrorPreview = mirrored
            legacy.recording.mirrorOutput = !mirrored
            legacy.recording.rotation = .clockwise90
            legacy.recording.zoom = 1.4
            legacy.script = "Сохранить текст"
            preferences.set(try JSONEncoder().encode(legacy), forKey: "settings.v1")
            let model = makeModel(preferences: preferences)
            XCTAssertEqual(model.settings.recording.mirrorOutput, mirrored)
            XCTAssertEqual(model.settings.recording.rotation, .clockwise90)
            XCTAssertEqual(model.settings.recording.zoom, 1.4)
            XCTAssertEqual(model.settings.script, legacy.script)
            XCTAssertNil(model.settings.mirrorPreview)
            model.mirrorCamera()
            model.flushSettings()
            let restored = makeModel(preferences: preferences)
            XCTAssertEqual(restored.settings.recording.mirrorOutput, !mirrored)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(preferences.data(forKey: "settings.v1"))) as? [String: Any])
            XCTAssertNil(json["mirrorPreview"], "The retired preference must not be saved again")
        }
    }

    @MainActor func testUnavailableCameraKeepsItsProfileWhenItReturns() async {
        let capture = FakeCapture(), preferences = MemoryPreferences()
        let model = makeModel(capture, preferences: preferences)
        model.rotateCamera(); model.mirrorCamera()
        let original = CameraSettings(model.settings.recording)
        capture.availableCameras.removeFirst()
        model.refreshDevices()
        XCTAssertEqual(model.settings.cameraID, "camera-b")
        XCTAssertEqual(CameraSettings(model.settings.recording), CameraSettings())
        model.flushSettings()
        let restored = makeModel(preferences: preferences)
        restored.selectCamera("camera-a")
        XCTAssertEqual(CameraSettings(restored.settings.recording), original)
    }

    @MainActor func testReconnectAndRecordingUseRestoredPreviewOptions() async throws {
        let capture = FakeCapture(), model = makeModel(capture)
        model.rotateCamera(); model.mirrorCamera()
        let expected = model.settings.recording
        model.selectAspect(.landscape)
        model.selectAspect(.portrait)
        XCTAssertEqual(capture.updatedOptions.last, expected)
        model.selectCamera("camera-b")
        capture.emit(.connected)
        model.selectCamera("camera-a")
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(capture.connections.last, "camera-a")
        XCTAssertEqual(capture.connectionOptions.last, expected)
        capture.emit(.connected)
        model.settings.countdown = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleRec-profile-test-\(UUID().uuidString)")
        model.settings.folderPath = folder.path
        defer { try? FileManager.default.removeItem(at: folder) }
        let started = expectation(description: "Recording started with the visible image")
        capture.onStart = { started.fulfill() }
        model.performPrimaryAction()
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(capture.startedOptions, expected)
        capture.emit(.started("mirror.mp4"))
        model.mirrorCamera(); model.rotateCamera(); model.selectCamera("camera-b"); model.selectAspect(.landscape)
        XCTAssertEqual(model.settings.cameraID, "camera-a")
        XCTAssertEqual(model.settings.recording, expected)
        XCTAssertEqual(capture.stops, 0)
        capture.emit(.failed("End of test"))
    }
}
