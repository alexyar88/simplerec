import XCTest
import AVFoundation
import AppKit
import SimpleRecCore
@testable import SimpleRec

final class MemoryPreferences: UserDefaults {
    private var values: [String: Any] = [:]
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

final class FakeCapture: CaptureDriving {
    @MainActor var onEvent: ((CaptureEvent) -> Void)?
    var previewSession: AVCaptureSession? { nil }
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

    @MainActor func testFirstPrimaryActionOnlyConnectsCamera() async {
        let capture = FakeCapture(), model = makeModel(capture)
        XCTAssertEqual(model.primaryTitle, "Включить камеру")
        model.performPrimaryAction()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(capture.connections, ["camera-a"])
        XCTAssertEqual(capture.starts, 0, "Connecting must never silently start a recording")
        capture.emit(.connected)
        XCTAssertEqual(model.primaryTitle, "Записать")
        XCTAssertEqual(model.phase, .idle)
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
        XCTAssertEqual(model.settings.cameraProfiles?["camera-a"], vertical)

        model.selectCamera("camera-b")
        XCTAssertEqual(CameraSettings(model.settings.recording), CameraSettings(), "A new camera must not inherit the other's rotation or crop")
        model.settings.recording.aspect = .landscape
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
        XCTAssertEqual(CameraSettings(restored.settings.recording), vertical)
        restored.selectCamera("camera-b")
        XCTAssertEqual(CameraSettings(restored.settings.recording), horizontal)
        restored.selectCamera("camera-a")
        XCTAssertEqual(CameraSettings(restored.settings.recording), vertical)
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
            XCTAssertEqual(model.settings.cameraProfiles?["camera-a"]?.mirrored, mirrored)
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
        model.mirrorCamera(); model.rotateCamera(); model.selectCamera("camera-b")
        XCTAssertEqual(model.settings.cameraID, "camera-a")
        XCTAssertEqual(model.settings.recording, expected)
        XCTAssertEqual(capture.stops, 0)
        capture.emit(.failed("End of test"))
    }
}
