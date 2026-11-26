import XCTest
import AVFoundation
@testable import SimpleRec
@testable import SimpleRecCore

/// Explicit suspension points reproduce races without timing-dependent sleeps.
@MainActor private final class Suspension {
    var continuation: CheckedContinuation<Void, Never>?
    var onWait: (() -> Void)?
    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            onWait?()
        }
    }
    func resume() { continuation?.resume(); continuation = nil }
}

final class ReliabilityTests: XCTestCase {
    @MainActor func testVoiceProcessingStaysBusyAndFallbackDoesNotClaimInterruptedVideo() {
        let capture = FakeCapture()
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false)
        capture.emit(.finishing(nil))
        capture.emit(.audioProcessing(0.42))
        XCTAssertEqual(model.phase, .finishing)
        XCTAssertTrue(model.primaryDisabled)
        XCTAssertEqual(model.status, "Обрабатываем звук… 42%")
        model.performPrimaryAction()
        XCTAssertEqual(capture.starts, 0)
        var result = RecordingResult(url: URL(fileURLWithPath: "/tmp/voice-fallback.mp4"), duration: 10, bytes: 1000, size: .zero)
        result.audioProcessingWarning = "Не удалось выровнять громкость. Недостаточно места."
        capture.emit(.saved(result, warning: nil))
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.audioProcessingProgress)
        XCTAssertFalse(model.savedFileWasInterrupted)
        XCTAssertEqual(model.lastFile, result.url)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.savedAudioWarning, result.audioProcessingWarning)
        XCTAssertEqual(model.savedFileMessage, "Видео сохранено с исходным звуком")
        capture.emit(.audioProcessing(1))
        XCTAssertNil(model.audioProcessingProgress, "Ignore late processing updates after completion")
        result.audioProcessingWarning = nil
        capture.emit(.saved(result, warning: nil))
        XCTAssertNil(model.savedAudioWarning)
    }

    @MainActor func testQuietSignalAndSilenceChangeTheMeterBeforeAndDuringRecording() {
        let capture = FakeCapture()
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false)
        capture.emit(.connected)
        for phase in [RecordingPhase.idle, .recording] {
            model.phase = phase
            capture.snapshot.audioLevel = 0.01
            model.tick()
            XCTAssertEqual(model.meterReading.segments, 6)
            XCTAssertEqual(model.meterReading.caption, "Звук есть")
            capture.snapshot.audioLevel = 0
            model.tick()
            XCTAssertEqual(model.meterReading.segments, 0)
            XCTAssertEqual(model.meterReading.caption, "Проверьте звук")
        }
    }

    @MainActor func testRecoveryScanDistinguishesUnavailableEmptyAndRecoverableFolder() async throws {
        let model = AppModel(engine: FakeCapture(), preferences: MemoryPreferences(), runUpdates: false)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        model.settings.folderPath = folder.path
        defer { try? FileManager.default.removeItem(at: folder) }

        func scan() async {
            model.scanRecovery()
            let finished = expectation(description: "Recovery scan finished")
            let observation = model.$scanningRecovery.first(where: { !$0 }).sink { _ in finished.fulfill() }
            await fulfillment(of: [finished], timeout: 3)
            observation.cancel()
        }

        await scan()
        XCTAssertNotNil(model.recoveryScanError)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await scan()
        XCTAssertNil(model.recoveryScanError)
        XCTAssertTrue(model.recoveries.isEmpty)
        let journal = RecordingManifest(id: UUID(), created: Date(), partialName: "draft.mp4", finalName: "take.mp4",
                                        includesAudio: true, width: 640, height: 360)
        try Data([0]).write(to: folder.appendingPathComponent(journal.partialName))
        try JSONEncoder().encode(journal).write(to: journal.journalURL(in: folder))
        await scan()
        XCTAssertEqual(model.recoveries.map(\.id), [journal.id])
        XCTAssertNil(model.recoveryScanError)
    }

    @MainActor func testCameraFailureDuringCountdownCancelsDeferredStart() async {
        let capture = FakeCapture(), delay = Suspension()
        let waiting = expectation(description: "Countdown suspended")
        delay.onWait = { waiting.fulfill() }
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false,
                             prepareFolder: { _ in }, countdownDelay: { await delay.wait() })
        capture.emit(.connected)
        model.performPrimaryAction()
        await fulfillment(of: [waiting], timeout: 2)
        capture.snapshot.connected = false
        capture.emit(.failed("Камера отключена"))
        delay.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(capture.starts, 0, "An interrupted countdown must never start a writer later")
    }

    @MainActor func testCancelledFolderPreparationCannotResetNextAttempt() async {
        let capture = FakeCapture(), first = Suspension(), second = Suspension()
        let waitingFirst = expectation(description: "First disk check")
        let waitingSecond = expectation(description: "Second disk check")
        first.onWait = { waitingFirst.fulfill() }; second.onWait = { waitingSecond.fulfill() }
        var attempts = 0
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false,
                             prepareFolder: { _ in
                                 attempts += 1
                                 if attempts == 1 { await first.wait() } else { await second.wait() }
                             })
        model.settings.countdown = 0
        capture.emit(.connected)
        model.performPrimaryAction()
        await fulfillment(of: [waitingFirst], timeout: 2)
        model.cancelCountdown()
        model.performPrimaryAction()
        await fulfillment(of: [waitingSecond], timeout: 2)
        first.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.phase, .preparing, "Old completion must not unlock the new attempt")
        XCTAssertEqual(capture.starts, 0)
        let started = expectation(description: "Second attempt starts once")
        capture.onStart = { started.fulfill() }
        second.resume()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(capture.starts, 1)
        XCTAssertEqual(model.phase, .starting)
        capture.emit(.failed("End of test"))
    }

    @MainActor func testDisconnectCancelsPendingPermissionAndIgnoresLateConnection() async {
        let capture = FakeCapture(), authorization = Suspension()
        let waiting = expectation(description: "Permission request")
        authorization.onWait = { waiting.fulfill() }
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false,
                             authorizeMedia: { _ in await authorization.wait(); return true })
        model.connect()
        await fulfillment(of: [waiting], timeout: 2)
        model.disconnect()
        authorization.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(model.connecting)
        XCTAssertFalse(model.connected)
        XCTAssertTrue(capture.connections.isEmpty)
        capture.emit(.connected)
        XCTAssertFalse(model.connected)
        XCTAssertFalse(capture.snapshot.connected)
    }

    @MainActor func testLateFirstFrameDoesNotUndoStop() async {
        let capture = FakeCapture()
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false)
        model.settings.script = "Текст"
        model.phase = .starting
        model.performPrimaryAction()
        XCTAssertEqual(model.phase, .finishing)
        capture.emit(.started("late.mp4"))
        XCTAssertEqual(model.phase, .finishing)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(capture.stops, 1)
        model.cancelCountdown()
        XCTAssertEqual(model.phase, .finishing)
    }

    @MainActor func testAudioChangesReconnectWithoutDependingOnAView() async {
        let capture = FakeCapture()
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false, authorizeMedia: { _ in true })
        capture.emit(.connected)
        model.settings.recording.includeAudio = false
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(capture.connections.count, 1)
        XCTAssertEqual(capture.connectionOptions.last?.includeAudio, false)
    }

    func testMalformedPreferencesKeepScriptAndValidIndependentValues() throws {
        let data = Data(#"{"script":"Важный сценарий","speed":-40,"countdown":-5,"recording":{"aspect":"landscape","quality":999,"rotation":90,"zoom":100,"includeAudio":false},"layout":{"fontSize":300},"workspace":{"showPreview":false,"previewOpacity":-2}}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(settings.script, "Важный сценарий")
        XCTAssertEqual(settings.speed, 40)
        XCTAssertEqual(settings.countdown, 3)
        XCTAssertEqual(settings.recording.aspect, .landscape)
        XCTAssertEqual(settings.recording.quality, .compact)
        XCTAssertEqual(settings.recording.rotation, .clockwise90)
        XCTAssertEqual(settings.recording.zoom, 2)
        XCTAssertFalse(settings.recording.includeAudio)
        XCTAssertEqual(settings.layout.fontSize, 64)
        XCTAssertEqual(settings.workspace?.showPreview, false)
        XCTAssertEqual(settings.workspace?.previewOpacity, 0.15)
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(roundTrip.script, settings.script)
        XCTAssertEqual(roundTrip.recording, settings.recording)
    }

    @MainActor func testBrokenSettingsRestoreBackupAndKeepUnreadableOriginal() throws {
        let preferences = MemoryPreferences()
        let model = AppModel(engine: FakeCapture(), preferences: preferences, runUpdates: false)
        model.settings.script = "Сохранённый сценарий"
        model.flushSettings()
        model.settings.speed = 150
        model.flushSettings()
        let broken = Data("{broken".utf8)
        preferences.set(broken, forKey: "settings.v1")
        let restored = AppModel(engine: FakeCapture(), preferences: preferences, runUpdates: false)
        XCTAssertEqual(restored.settings.script, "Сохранённый сценарий")
        XCTAssertEqual(preferences.data(forKey: "settings.unreadable"), broken)
        XCTAssertNotNil(restored.errorMessage)
    }

    @MainActor func testSavedFileDetailsDoNotChangeWithNextRecordingMetrics() async {
        let capture = FakeCapture()
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false)
        capture.emit(.saved(RecordingResult(url: URL(fileURLWithPath: "/tmp/result.mp4"), duration: 75, bytes: 12_000_000, size: .zero), warning: nil))
        let details = model.savedFileDetails
        XCTAssertTrue(details.hasPrefix("01:15"))
        model.seconds = 0; model.bytes = 0
        capture.emit(.failed("Next attempt failed"))
        XCTAssertEqual(model.savedFileDetails, details)
    }

    @MainActor func testStartingRecordingKeepsHiddenScriptPausedAndProgressStaysBounded() async {
        let capture = FakeCapture()
        let model = AppModel(engine: capture, preferences: MemoryPreferences(), runUpdates: false)
        model.settings.script = "Сценарий для съёмки"
        model.setMetrics(height: 800, viewportHeight: 200, paragraphs: [0, 400])
        model.setPrompterVisible(false)
        capture.emit(.started("test.mp4"))
        XCTAssertFalse(model.workspace.showPrompter)
        XCTAssertFalse(model.playing)
        model.scrollOffset = 400
        XCTAssertGreaterThan(model.scriptProgress, 0)
        XCTAssertLessThan(model.scriptProgress, 1)
        model.scrollOffset = 9999
        XCTAssertEqual(model.scriptProgress, 1)
        model.textFinished = true
        XCTAssertEqual(model.scriptPositionLabel, "Текст прочитан")
        model.resetPrompter()
        XCTAssertEqual(model.scriptProgress, 0)
    }
}
