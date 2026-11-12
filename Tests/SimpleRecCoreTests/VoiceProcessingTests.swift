import XCTest
import AVFoundation
import AudioToolbox
@testable import SimpleRecCore

final class VoiceProcessingTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("simplerec-voice-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testEncodedVoiceLoudnessVideoPassthroughAndSync() async throws {
        let folder = try temporaryFolder()
        let raw = try await fixture(in: folder, seconds: 6, audioDelayFrames: 3)
        let originalBytes = try Data(contentsOf: raw.url)
        let destination = folder.appendingPathComponent("processed.mp4")
        try await VoiceProcessing.process(raw.url, to: destination, progress: { _ in })
        let info = try await MediaValidation.inspect(destination, requiresAudio: true)
        XCTAssertEqual(info.duration, raw.duration, accuracy: 0.04)
        XCTAssertEqual(try Data(contentsOf: raw.url), originalBytes, "Processing must not mutate its source")
        let before = try await audioSamples(raw.url), after = try await audioSamples(destination)
        var sourceMeter = VoiceLoudnessMeter(), outputMeter = VoiceLoudnessMeter()
        sourceMeter.append(before.samples); outputMeter.append(after.samples)
        XCTAssertEqual(outputMeter.integrated, VoiceProcessing.targetLUFS, accuracy: 1.0)
        XCTAssertGreaterThan(outputMeter.integrated, sourceMeter.integrated + 3)
        XCTAssertLessThan(after.samples.map { abs($0) }.max()!, 0.9)
        XCTAssertEqual(before.start, after.start, accuracy: 0.022)
        XCTAssertEqual(Double(before.samples.count), Double(after.samples.count), accuracy: 1024)
        // Leading microphone delay remains silence, rather than shifting speech to time zero.
        XCTAssertLessThan(after.samples.prefix(2_000).map { abs($0) }.max()!, 0.001)
        let sourceVideo = try await packets(raw.url, mediaType: .video)
        let outputVideo = try await packets(destination, mediaType: .video)
        XCTAssertEqual(sourceVideo.data, outputVideo.data, "Every H.264 packet must pass through unchanged")
        XCTAssertEqual(sourceVideo.times, outputVideo.times, "Video timestamps must not move")
    }

    func testProcessingFailurePublishesOriginalAndRemovesOnlyItsOwnTemporaryFile() async throws {
        let folder = try temporaryFolder(), raw = try await fixture(in: folder, seconds: 1)
        let originalBytes = try Data(contentsOf: raw.url)
        let destination = folder.appendingPathComponent("fallback.mp4")
        let result = try await RecordingFinalization.save(source: raw.url, to: destination,
            includesAudio: true, enhanceVoice: true, progress: { _ in }, process: { _, temporary, _ in
                try Data("unfinished output".utf8).write(to: temporary)
                throw RecordingError.message("Simulated disk failure")
            })
        XCTAssertFalse(result.voiceProcessed)
        XCTAssertNotNil(result.audioProcessingWarning)
        XCTAssertEqual(try Data(contentsOf: destination), originalBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["fallback.mp4"])
    }

    func testOptOutDoesNotDecodeOrChangeAudioAndDestinationCollisionKeepsSource() async throws {
        let folder = try temporaryFolder(), raw = try await fixture(in: folder, seconds: 1)
        let originalBytes = try Data(contentsOf: raw.url)
        let destination = folder.appendingPathComponent("unchanged.mp4")
        let result = try await RecordingFinalization.save(source: raw.url, to: destination,
            includesAudio: true, enhanceVoice: false, progress: { _ in }, process: { _, _, _ in
                XCTFail("Disabled processing must not run")
            })
        XCTAssertFalse(result.voiceProcessed)
        XCTAssertNil(result.audioProcessingWarning)
        XCTAssertEqual(try Data(contentsOf: destination), originalBytes)
        do {
            _ = try await RecordingFinalization.save(source: destination, to: destination,
                includesAudio: true, enhanceVoice: true, progress: { _ in })
            XCTFail("Must not overwrite an existing destination")
        } catch { XCTAssertEqual(try Data(contentsOf: destination), originalBytes) }
    }

    func testSilentTrackRemainsSilent() async throws {
        let folder = try temporaryFolder(), raw = try await fixture(in: folder, seconds: 1, silence: true)
        let destination = folder.appendingPathComponent("silent.mp4")
        try await VoiceProcessing.process(raw.url, to: destination, progress: { _ in })
        let after = try await audioSamples(destination)
        XCTAssertLessThan(after.samples.map { abs($0) }.max()!, 0.00001)
    }

    private func fixture(in folder: URL, seconds: Int, audioDelayFrames: Int = 0, silence: Bool = false) async throws -> RecordingResult {
        var options = RecordingOptions()
        options.aspect = .landscape; options.enhanceVoice = false
        let writer = try RecordingWriter(folder: folder, source: CGSize(width: 160, height: 90), options: options, realTime: false)
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pixelBuffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels)!, 64, CVPixelBufferGetBytesPerRow(pixels) * 90)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let limit = seconds * 30
        var videoFrame = 0, audioFrame = audioDelayFrames
        let deadline = Date().addingTimeInterval(20)
        while videoFrame < limit || audioFrame < limit {
            guard Date() < deadline else { throw RecordingError.message("Fixture writer stalled") }
            if videoFrame < limit, writer.videoReady {
                _ = try writer.appendVideo(pixels, at: CMTime(value: Int64(210 + videoFrame), timescale: 30))
                videoFrame += 1
                if videoFrame == limit { writer.markVideoFinished() }
            }
            if audioFrame < limit, videoFrame > 0, writer.audioReady {
                _ = try writer.appendAudio(sample(frame: audioFrame, silence: silence))
                audioFrame += 1
                if audioFrame == limit { writer.markAudioFinished() }
            }
            try await Task.sleep(nanoseconds: 100_000)
        }
        return try await writer.finish()
    }

    private func sample(frame: Int, silence: Bool) throws -> CMSampleBuffer {
        let count = 1600
        var samples = (0..<count).map { i -> Float in
            if silence { return 0 }
            let n = frame * count + i
            let amplitude = (frame / 45) % 2 == 0 ? 0.015 : 0.12
            return Float(amplitude * (sin(Double(n) * 2 * .pi * 220 / 48_000)
                                      + 0.25 * sin(Double(n) * 2 * .pi * 880 / 48_000)))
        }
        if frame == 60 && !silence { samples[700] = 0.95 }
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 4,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: count * 4, flags: 0, blockBufferOut: &block), noErr)
        let data = try XCTUnwrap(block)
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data,
            offsetIntoDestination: 0, dataLength: count * 4) }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: Int64(7 * 48_000 + frame * count), timescale: 48_000), decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: nil, dataBuffer: data, formatDescription: format,
            sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    private func audioSamples(_ url: URL) async throws -> (samples: [Float], start: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output); XCTAssertTrue(reader.startReading())
        var samples: [Float] = [], start = 0.0
        while let buffer = output.copyNextSampleBuffer() {
            if samples.isEmpty { start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds }
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
            var chunk = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            samples += chunk
        }
        XCTAssertEqual(reader.status, .completed)
        return (samples, start)
    }

    private func packets(_ url: URL, mediaType: AVMediaType) async throws -> (data: [Data], times: [Double]) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: mediaType)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output); XCTAssertTrue(reader.startReading())
        var packets: [Data] = [], times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            // AVAssetReader can vend zero-sample end-of-track markers without data.
            if CMSampleBufferGetNumSamples(sample) == 0 { continue }
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var data = Data(count: CMBlockBufferGetDataLength(block))
            data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            packets.append(data); times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
        }
        XCTAssertEqual(reader.status, .completed)
        return (packets, times)
    }
}
