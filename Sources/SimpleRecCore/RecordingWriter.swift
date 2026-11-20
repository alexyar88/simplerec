import Foundation
import AVFoundation
import CoreImage
import AudioToolbox

public struct RecordingManifest: Codable, Identifiable, Sendable {
    public let id: UUID
    public let created: Date
    public let partialName: String
    public let finalName: String
    public let includesAudio: Bool
    public let width: Int
    public let height: Int
    public var enhanceVoice: Bool? = nil // Absent in journals written before voice processing.
    public func journalURL(in folder: URL) -> URL { folder.appendingPathComponent(".simplerec-\(id.uuidString).json") }
}

public struct RecordingResult: Sendable {
    public let url: URL
    public let duration: Double
    public let bytes: Int64
    public let size: CGSize
    public var voiceProcessed = false
    public var audioProcessingWarning: String? = nil
}

/// All append calls must be serialized. Finish only after the producer has detached this writer.
public final class RecordingWriter {
    public let manifest: RecordingManifest
    public let folder: URL
    public let partialURL: URL
    public let finalURL: URL
    public let geometry: CropGeometry
    public let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let options: RecordingOptions
    private var origin: CMTime?
    private var lastVideoTime: CMTime?
    private var lastAudioTime: CMTime?
    public private(set) var videoEndTime: CMTime?
    public private(set) var audioEndTime: CMTime?
    private var videoEnded = false
    private var audioEnded = false
    public private(set) var frameCount = 0
    public private(set) var audioCount = 0
    public private(set) var droppedFrames = 0
    public private(set) var duration: Double = 0
    public var videoReady: Bool { !videoEnded && video.isReadyForMoreMediaData }
    public var audioReady: Bool { !audioEnded && (audio?.isReadyForMoreMediaData ?? true) }

    public init(folder: URL, source: CGSize, options: RecordingOptions, realTime: Bool = true,
                fragmentSeconds: Double = 10, context: CIContext? = nil) throws {
        self.folder = folder
        self.options = options
        self.geometry = CropGeometry(source: source, options: options)
        self.context = context ?? CIContext(options: [.cacheIntermediates: false])
        let id = UUID()
        let date = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stem = "\(formatter.string(from: date))_\(id.uuidString.prefix(8))"
        manifest = RecordingManifest(id: id, created: date, partialName: ".\(stem).partial.mp4",
                                     finalName: "\(stem).mp4", includesAudio: options.includeAudio,
                                     width: Int(geometry.output.width), height: Int(geometry.output.height),
                                     enhanceVoice: options.enhanceVoice)
        partialURL = folder.appendingPathComponent(manifest.partialName)
        finalURL = folder.appendingPathComponent(manifest.finalName)
        writer = try AVAssetWriter(outputURL: partialURL, fileType: .mp4)
        // The initial fragment makes short interrupted sessions recoverable too.
        writer.movieFragmentInterval = CMTime(seconds: fragmentSeconds, preferredTimescale: 600)
        writer.initialMovieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: manifest.width,
            AVVideoHeightKey: manifest.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: options.quality.bitRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoAllowFrameReorderingKey: false
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        video.expectsMediaDataInRealTime = realTime
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: manifest.width,
            kCVPixelBufferHeightKey as String: manifest.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        if options.includeAudio {
            audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000
            ])
            audio?.expectsMediaDataInRealTime = realTime
        } else { audio = nil }
        guard writer.canAdd(video) else { throw RecordingError.message("Не удалось настроить кодирование H.264.") }
        writer.add(video)
        if let audio {
            guard writer.canAdd(audio) else { throw RecordingError.message("Не удалось настроить запись звука AAC.") }
            writer.add(audio)
        }
        try JSONEncoder().encode(manifest).write(to: manifest.journalURL(in: folder), options: .atomic)
        guard writer.startWriting() else {
            throw writer.error ?? RecordingError.message("Не удалось создать MP4 в выбранной папке.")
        }
    }

    public static func processedImage(_ image: CIImage, geometry: CropGeometry, mirrored: Bool) -> CIImage {
        var output = image.transformed(by: geometry.sourceTransform).cropped(to: geometry.crop)
            .transformed(by: CGAffineTransform(translationX: -geometry.crop.minX, y: -geometry.crop.minY))
            .transformed(by: CGAffineTransform(scaleX: geometry.output.width / geometry.crop.width,
                                               y: geometry.output.height / geometry.crop.height))
        if mirrored {
            output = output.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: geometry.output.width, ty: 0))
        }
        return output.cropped(to: CGRect(origin: .zero, size: geometry.output))
    }

    @discardableResult
    public func appendVideo(_ buffer: CVPixelBuffer, at timestamp: CMTime, duration frameDuration: CMTime = .invalid) throws -> Bool {
        guard writer.status == .writing else {
            throw writer.error ?? RecordingError.message("Запись видео прервана.")
        }
        guard timestamp.isNumeric else { throw RecordingError.message("Камера передала кадр без метки времени.") }
        if let lastVideoTime, timestamp < lastVideoTime {
            throw RecordingError.message("Время камеры изменилось во время записи.")
        }
        if lastVideoTime == timestamp { droppedFrames += 1; return false }
        guard video.isReadyForMoreMediaData else { droppedFrames += 1; return false }
        if origin == nil { origin = timestamp; writer.startSession(atSourceTime: timestamp) }
        guard let pool = adaptor.pixelBufferPool else { throw RecordingError.message("Не удалось выделить видеобуфер.") }
        var result: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &result)
        guard status == kCVReturnSuccess, let result else { throw RecordingError.message("Недостаточно памяти для видеобуфера.") }
        let image = Self.processedImage(CIImage(cvPixelBuffer: buffer), geometry: geometry, mirrored: options.mirrorOutput)
        context.render(image, to: result, bounds: CGRect(origin: .zero, size: geometry.output), colorSpace: colorSpace)
        guard adaptor.append(result, withPresentationTime: timestamp) else {
            throw writer.error ?? RecordingError.message("Не удалось записать видеокадр.")
        }
        frameCount += 1
        lastVideoTime = timestamp
        let end = timestamp + (frameDuration.isNumeric && frameDuration > .zero ? frameDuration : CMTime(value: 1, timescale: 30))
        videoEndTime = end
        duration = (end - origin!).seconds
        return true
    }

    @discardableResult
    public func appendAudio(_ sample: CMSampleBuffer) throws -> Bool {
        try appendAudioIfReady(sample) == .appended
    }

    public enum AudioAppendResult { case appended, skipped, retry }

    public func appendAudioIfReady(_ sample: CMSampleBuffer) throws -> AudioAppendResult {
        guard let audio, !audioEnded else { return .skipped }
        guard writer.status == .writing else { throw writer.error ?? RecordingError.message("Запись звука прервана.") }
        guard let origin else { return .retry }
        let time = sample.presentationTimeStamp
        guard time.isNumeric else { throw RecordingError.message("Микрофон передал звук без метки времени.") }
        if let lastAudioTime, time < lastAudioTime {
            throw RecordingError.message("Время микрофона изменилось во время записи.")
        }
        if lastAudioTime == time { return .skipped }
        // The writer edits a straddling buffer at the session boundary. Only discard wholly earlier audio.
        if time < origin && (!sample.duration.isNumeric || time + sample.duration <= origin) { return .skipped }
        guard audio.isReadyForMoreMediaData else { return .retry }
        guard audio.append(sample) else { throw writer.error ?? RecordingError.message("Не удалось записать звук.") }
        audioCount += 1
        lastAudioTime = time
        audioEndTime = sample.duration.isNumeric ? time + sample.duration : time
        return .appended
    }

    /// Signal each producer's end independently so fragment interleaving can drain the other track.
    public func markVideoFinished() {
        if !videoEnded, origin != nil, writer.status == .writing { video.markAsFinished(); videoEnded = true }
    }
    public func markAudioFinished() {
        if !audioEnded, origin != nil, writer.status == .writing { audio?.markAsFinished(); audioEnded = true }
    }

    public func finish(audioProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> RecordingResult {
        guard frameCount > 0 else {
            // Only an empty recording is discarded. Never cancel a writer containing media.
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: manifest.journalURL(in: folder))
            throw RecordingError.message("Камера не передала ни одного кадра. Запись не создана.")
        }
        if writer.status == .writing {
            if let videoEndTime {
                // A disconnected camera can leave a few seconds of audio after the last frame.
                writer.endSession(atSourceTime: videoEndTime)
            }
            markVideoFinished()
            markAudioFinished()
            await withCheckedContinuation { continuation in
                writer.finishWriting { continuation.resume() }
            }
        }
        guard writer.status == .completed else {
            throw writer.error ?? RecordingError.message("MP4 не завершён. Частичная запись сохранена для восстановления.")
        }
        let source = partialURL, destination = finalURL, options = options
        let result = try await Task.detached(priority: .userInitiated) {
            try await RecordingFinalization.save(source: source, to: destination,
                includesAudio: options.includeAudio, enhanceVoice: options.enhanceVoice, progress: audioProgress)
        }.value
        try? FileManager.default.removeItem(at: manifest.journalURL(in: folder))
        return result
    }
}

public enum MediaValidation {
    public static func inspect(_ url: URL, requiresAudio: Bool) async throws -> (duration: Double, size: CGSize) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videos = try await asset.loadTracks(withMediaType: .video)
        guard let track = videos.first, duration.isFinite, duration > 0, FileSpace.bytes(at: url) > 0 else {
            throw RecordingError.message("Видеофайл не прошёл проверку: нет доступного видео.")
        }
        let size = try await track.load(.naturalSize)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 320, height: 320)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        _ = try generator.copyCGImage(at: .zero, actualTime: nil)
        _ = try generator.copyCGImage(at: CMTime(seconds: max(0, duration - 0.15), preferredTimescale: 600), actualTime: nil)
        if requiresAudio {
            let audios = try await asset.loadTracks(withMediaType: .audio)
            guard let audio = audios.first else { throw RecordingError.message("В файле отсутствует звуковая дорожка. Частичная запись сохранена.") }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            guard reader.canAdd(output) else { throw RecordingError.message("Не удалось проверить звуковую дорожку.") }
            reader.add(output)
            guard reader.startReading(), output.copyNextSampleBuffer() != nil else {
                throw RecordingError.message("В звуковой дорожке нет доступных данных.")
            }
            reader.cancelReading()
        }
        return (duration, size)
    }
}
