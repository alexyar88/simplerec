import XCTest
@testable import SimpleRecCore

final class VoiceDSPTests: XCTestCase {
    private func tone(seconds: Double, amplitude: Double, frequency: Double = 997) -> [Float] {
        (0..<Int(seconds * 48_000)).map { Float(amplitude * sin(Double($0) * 2 * .pi * frequency / 48_000)) }
    }

    func testLoudnessCalibrationAndGatingOutPauses() {
        let signal = tone(seconds: 3, amplitude: 0.1)
        var meter = VoiceLoudnessMeter()
        meter.append(signal)
        XCTAssertEqual(meter.integrated, -23.01, accuracy: 0.06)
        meter.append([Float](repeating: 0, count: 48_000 * 10))
        meter.append(signal)
        XCTAssertEqual(meter.integrated, -23.01, accuracy: 0.3, "Pauses must not pull speech loudness down")
    }

    func testShortAndSilentTakesHaveFiniteSafeBehaviour() {
        var silent = VoiceLoudnessMeter()
        silent.append([Float](repeating: 0, count: 480))
        XCTAssertEqual(silent.integrated, -.infinity)
        var short = VoiceLoudnessMeter()
        short.append(tone(seconds: 0.05, amplitude: 0.1))
        XCTAssertEqual(short.integrated, -23.01, accuracy: 0.2)
        var limiter = VoiceLimiter()
        XCTAssertEqual(limiter.process([0, 0, 0], future: []), [0, 0, 0])
    }

    func testCompressorReducesLoudQuietDifferenceWithoutAmplifyingSilence() {
        var compressor = VoiceCompressor(gainDB: 0)
        let quiet = compressor.process(tone(seconds: 2, amplitude: 0.05))
        let loud = compressor.process(tone(seconds: 2, amplitude: 0.5))
        func rms(_ values: [Float]) -> Double {
            let stable = values.suffix(48_000)
            return sqrt(stable.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(stable.count))
        }
        let difference = 20 * log10(rms(loud) / rms(quiet))
        XCTAssertLessThan(difference, 15)
        XCTAssertGreaterThan(difference, 6, "Keep expression instead of flattening all dynamics")
        XCTAssertEqual(compressor.process([0, 0, 0]), [0, 0, 0])
    }

    func testLimiterCatchesFirstAndBoundaryTransientsWithoutChangingLength() {
        var signal = tone(seconds: 0.15, amplitude: 0.7)
        signal[0] = 8; signal[1024] = -6; signal[signal.count - 1] = 4
        var wholeLimiter = VoiceLimiter()
        let whole = wholeLimiter.process(signal, future: [])
        var chunkedLimiter = VoiceLimiter(), chunked: [Float] = []
        for start in stride(from: 0, to: signal.count, by: 1024) {
            let end = min(signal.count, start + 1024)
            let futureEnd = min(signal.count, end + VoiceLimiter.lookahead)
            chunked += chunkedLimiter.process(Array(signal[start..<end]), future: Array(signal[end..<futureEnd]))
        }
        XCTAssertEqual(chunked.count, signal.count)
        XCTAssertEqual(chunked, whole, "Processing buffer boundaries must be inaudible")
        XCTAssertLessThanOrEqual(chunked.map { Double(abs($0)) }.max()!, VoiceLimiter.ceiling + 1e-7)
        XCTAssertTrue(chunked.allSatisfy(\.isFinite))
    }

    func testVoiceSettingMigratesAndPreservesOptOut() throws {
        for json in ["{}", "{\"enhanceVoice\":\"broken\"}"] {
            XCTAssertTrue(try JSONDecoder().decode(RecordingOptions.self, from: Data(json.utf8)).enhanceVoice)
        }
        var options = RecordingOptions()
        options.enhanceVoice = false
        let restored = try JSONDecoder().decode(RecordingOptions.self, from: JSONEncoder().encode(options))
        XCTAssertFalse(restored.enhanceVoice)
    }

    func testLegacyRecoveryJournalDoesNotEnableNewProcessing() throws {
        let manifest = RecordingManifest(id: UUID(), created: Date(), partialName: ".take.partial.mp4",
            finalName: "take.mp4", includesAudio: true, width: 640, height: 360)
        let data = try JSONEncoder().encode(manifest)
        XCTAssertNil(try JSONDecoder().decode(RecordingManifest.self, from: data).enhanceVoice)
        var enabled = manifest
        enabled.enhanceVoice = true
        XCTAssertEqual(try JSONDecoder().decode(RecordingManifest.self, from: JSONEncoder().encode(enabled)).enhanceVoice, true)
    }
}
