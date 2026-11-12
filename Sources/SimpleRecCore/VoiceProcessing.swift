import Foundation
import AVFoundation
import AudioToolbox

/// Offline processing of SimpleRec's mono voice track. Video packets pass through
/// unchanged. All readers, DSP state and output files belong to this one operation.
enum VoiceProcessing {
    static let targetLUFS = -16.0
    static let maximumBoostDB = 24.0

    static func process(_ source: URL, to destination: URL,
                        progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw RecordingError.message("Временный файл обработки уже существует.")
        }
        let folder = destination.deletingLastPathComponent()
        guard FileSpace.available(at: folder) > FileSpace.bytes(at: source) + 128 * 1_024 * 1_024 else {
            throw RecordingError.message("Для обработки звука не хватает свободного места.")
        }
        let asset = AVURLAsset(url: source)
        guard let audio = try await asset.loadTracks(withMediaType: .audio).first,
              let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingError.message("Не найдены дорожки для обработки звука.")
        }
        let duration = try await asset.load(.duration)
        let reporter = VoiceProgress(progress)
        let original = try measure(asset: asset, track: audio, duration: duration.seconds,
                                   progress: { reporter.report($0 * 0.2) })
        // Near-silence must not become loud hiss. A bounded, constant gain also
        // avoids increasing gain in pauses or after a very quiet microphone dropout.
        let bypass = !original.isFinite || original < -60
        let inputDB = bypass ? 0 : min(maximumBoostDB, -18 - original)
        let compressed = try measure(asset: asset, track: audio, duration: duration.seconds,
                                     compressor: VoiceCompressor(gainDB: inputDB, bypass: bypass),
                                     progress: { reporter.report(0.2 + $0 * 0.2) })
        let makeupDB = bypass || !compressed.isFinite ? 0 : min(maximumBoostDB - inputDB, targetLUFS - compressed)
        let formats = try await video.load(.formatDescriptions)
        let transform = try await video.load(.preferredTransform)
        var attenuation = 1.0
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: destination) } }
        for attempt in 0..<2 {
            try Task.checkCancellation()
            try await render(asset: asset, audio: audio, video: video, videoFormat: formats.first,
                             transform: transform, duration: duration, to: destination,
                             inputDB: inputDB, makeupDB: makeupDB, bypass: bypass, attenuation: attenuation,
                             progress: { reporter.report(0.4 + $0 * 0.45) })
            // Inspect the *encoded* AAC at 4× sample rate, including codec overshoot.
            // If necessary, re-render from the original with extra fixed headroom.
            let encoded = AVURLAsset(url: destination)
            guard let encodedTrack = try await encoded.loadTracks(withMediaType: .audio).first else {
                throw RecordingError.message("В обработанном файле нет звука.")
            }
            let peak = try oversampledPeak(asset: encoded, track: encodedTrack, duration: duration.seconds,
                                           progress: { reporter.report(0.85 + $0 * 0.1) })
            if peak <= pow(10, -1.0 / 20) {
                _ = try await MediaValidation.inspect(destination, requiresAudio: true)
                reporter.report(1)
                completed = true
                return
            }
            guard attempt == 0 else { throw RecordingError.message("Не удалось безопасно ограничить пики звука.") }
            attenuation *= pow(10, -1.5 / 20) / peak
            try FileManager.default.removeItem(at: destination)
        }
    }

    private static func measure(asset: AVAsset, track: AVAssetTrack, duration: Double,
                                compressor: VoiceCompressor? = nil,
                                progress: (Double) -> Void) throws -> Double {
        let reader = try VoicePCMReader(asset: asset, track: track)
        var meter = VoiceLoudnessMeter(), compressor = compressor
        while let chunk = try reader.next() {
            try Task.checkCancellation()
            meter.append(compressor?.process(chunk.samples) ?? chunk.samples)
            progress(min(1, Double(meter.sampleCount) / 48_000 / max(duration, 0.001)))
        }
        guard meter.sampleCount > 0 else { throw RecordingError.message("Звуковая дорожка пуста.") }
        return meter.integrated
    }

    private static func oversampledPeak(asset: AVAsset, track: AVAssetTrack, duration: Double,
                                        progress: (Double) -> Void) throws -> Double {
        let reader = try VoicePCMReader(asset: asset, track: track, sampleRate: 192_000)
        var peak = 0.0, count = 0
        while let chunk = try reader.next() {
            try Task.checkCancellation()
            for sample in chunk.samples { peak = max(peak, Double(abs(sample))) }
            count += chunk.samples.count
            progress(min(1, Double(count) / 192_000 / max(duration, 0.001)))
        }
        guard count > 0 else { throw RecordingError.message("Не удалось проверить обработанный звук.") }
        return peak
    }

    private static func render(asset: AVAsset, audio: AVAssetTrack, video: AVAssetTrack,
                               videoFormat: CMFormatDescription?, transform: CGAffineTransform,
                               duration: CMTime, to destination: URL, inputDB: Double, makeupDB: Double,
                               bypass: Bool, attenuation: Double,
                               progress: (Double) -> Void) async throws {
        let videoReader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else { throw RecordingError.message("Не удалось прочитать видео.") }
        videoReader.add(videoOutput)
        let stream = try VoiceProcessedStream(asset: asset, track: audio, inputDB: inputDB,
                                              makeupDB: makeupDB, bypass: bypass, attenuation: attenuation)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.transform = transform
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000
        ])
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw RecordingError.message("Не удалось создать MP4 с обработанным звуком.")
        }
        writer.add(videoInput); writer.add(audioInput)
        writer.shouldOptimizeForNetworkUse = true
        defer {
            videoReader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard videoReader.startReading(), writer.startWriting() else {
            throw writer.error ?? videoReader.error ?? RecordingError.message("Не удалось начать обработку MP4.")
        }
        writer.startSession(atSourceTime: .zero)
        var videoEnded = false, audioEnded = false
        var lastProgress = Date()
        var lastDiskCheck = Date()
        while !videoEnded || !audioEnded {
            try Task.checkCancellation()
            guard writer.status == .writing else {
                throw writer.error ?? RecordingError.message("Запись обработанного MP4 прервана.")
            }
            var advanced = false
            try autoreleasepool {
                // Drain tracks independently: withholding either one can deadlock interleaving.
                if !videoEnded, videoInput.isReadyForMoreMediaData {
                    if let sample = videoOutput.copyNextSampleBuffer() {
                        guard videoInput.append(sample) else { throw writer.error ?? RecordingError.message("Не удалось скопировать видео.") }
                    } else {
                        guard videoReader.status == .completed else {
                            throw videoReader.error ?? RecordingError.message("Не удалось дочитать видео.")
                        }
                        videoInput.markAsFinished(); videoEnded = true
                    }
                    advanced = true
                }
                if !audioEnded, audioInput.isReadyForMoreMediaData {
                    if let chunk = try stream.next() {
                        guard audioInput.append(try chunk.makeSampleBuffer()) else {
                            throw writer.error ?? RecordingError.message("Не удалось записать обработанный звук.")
                        }
                        progress(min(1, chunk.time.seconds / max(duration.seconds, 0.001)))
                    } else { audioInput.markAsFinished(); audioEnded = true }
                    advanced = true
                }
            }
            if Date().timeIntervalSince(lastDiskCheck) > 2 {
                guard FileSpace.available(at: destination.deletingLastPathComponent()) > 32 * 1_024 * 1_024 else {
                    throw RecordingError.message("Место на диске закончилось во время обработки звука.")
                }
                lastDiskCheck = Date()
            }
            if advanced { lastProgress = Date() }
            else {
                guard Date().timeIntervalSince(lastProgress) < 30 else {
                    throw RecordingError.message("Кодировщик звука перестал отвечать.")
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        writer.endSession(atSourceTime: duration)
        await withCheckedContinuation { continuation in writer.finishWriting { continuation.resume() } }
        guard writer.status == .completed else {
            throw writer.error ?? RecordingError.message("Обработанный MP4 не завершён.")
        }
    }
}

private final class VoiceProgress {
    private let callback: @Sendable (Double) -> Void
    private var last = -0.01
    init(_ callback: @escaping @Sendable (Double) -> Void) { self.callback = callback }
    func report(_ value: Double) {
        let value = min(1, max(0, value))
        if value >= last + 0.01 || value == 1 { last = value; callback(value) }
    }
}

private struct VoicePCMChunk {
    var samples: [Float]
    let time: CMTime
    let format: CMFormatDescription

    func makeSampleBuffer() throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        let bytes = samples.count * MemoryLayout<Float>.size
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes,
            flags: 0, blockBufferOut: &block) == noErr, let block else {
            throw RecordingError.message("Недостаточно памяти для обработки звука.")
        }
        let copied = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sampleSize = MemoryLayout<Float>.size
        var sample: CMSampleBuffer?
        guard copied == noErr, CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
            formatDescription: format, sampleCount: samples.count, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample) == noErr, let sample else {
            throw RecordingError.message("Не удалось создать буфер обработанного звука.")
        }
        return sample
    }
}

private final class VoicePCMReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private let sampleRate: Double
    init(asset: AVAsset, track: AVAssetTrack, sampleRate: Double = 48_000) throws {
        self.sampleRate = sampleRate
        reader = try AVAssetReader(asset: asset)
        // AudioMixOutput supports sample-rate conversion, including 4× peak inspection.
        output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw RecordingError.message("Не удалось декодировать звук.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecordingError.message("Не удалось прочитать звук.") }
    }
    deinit { reader.cancelReading() }

    func next() throws -> VoicePCMChunk? {
        try autoreleasepool {
            guard let sample = output.copyNextSampleBuffer() else {
                guard reader.status == .completed else {
                    throw reader.error ?? RecordingError.message("Чтение звука было прервано.")
                }
                return nil
            }
            guard let block = CMSampleBufferGetDataBuffer(sample),
                  let format = CMSampleBufferGetFormatDescription(sample),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format),
                  asbd.pointee.mSampleRate == sampleRate, asbd.pointee.mChannelsPerFrame == 1,
                  asbd.pointee.mBytesPerFrame == 4,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
                throw RecordingError.message("Неподдерживаемый формат звука для обработки.")
            }
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, CMBlockBufferGetDataLength(block) == count * 4 else {
                throw RecordingError.message("Повреждён звуковой буфер.")
            }
            var samples = [Float](repeating: 0, count: count)
            let copied = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress!)
            }
            guard copied == noErr, samples.allSatisfy(\.isFinite) else {
                throw RecordingError.message("Звуковая дорожка содержит некорректные данные.")
            }
            return VoicePCMChunk(samples: samples, time: CMSampleBufferGetPresentationTimeStamp(sample), format: format)
        }
    }
}

private final class VoiceProcessedStream {
    private let reader: VoicePCMReader
    private var compressor: VoiceCompressor
    private var limiter = VoiceLimiter()
    private let makeup: Float
    private let attenuation: Float
    private var pending: [VoicePCMChunk] = []
    private var ended = false

    init(asset: AVAsset, track: AVAssetTrack, inputDB: Double, makeupDB: Double,
         bypass: Bool, attenuation: Double) throws {
        reader = try VoicePCMReader(asset: asset, track: track)
        compressor = VoiceCompressor(gainDB: inputDB, bypass: bypass)
        makeup = Float(pow(10, makeupDB / 20)); self.attenuation = Float(attenuation)
    }
    func next() throws -> VoicePCMChunk? {
        while !ended && (pending.isEmpty || pending.dropFirst().reduce(0, { $0 + $1.samples.count }) < VoiceLimiter.lookahead) {
            if var chunk = try reader.next() {
                chunk.samples = compressor.process(chunk.samples).map { $0 * makeup }
                pending.append(chunk)
            } else { ended = true }
        }
        guard !pending.isEmpty else { return nil }
        var chunk = pending.removeFirst()
        let future = Array(pending.lazy.flatMap(\.samples).prefix(VoiceLimiter.lookahead))
        chunk.samples = limiter.process(chunk.samples, future: future).map { $0 * attenuation }
        return chunk
    }
}
