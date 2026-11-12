import Foundation
import AVFoundation
import AudioToolbox
import CoreImage
import SimpleRecCore
import Darwin

@main
struct RecordingSmoke {
    static func main() async {
        do {
            let arguments = CommandLine.arguments
            let folder = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : "/tmp/simplerec-smoke", isDirectory: true)
            try FileSpace.prepare(folder)
            if arguments.contains("--recover") {
                let items = RecordingRecovery.find(in: folder)
                guard !items.isEmpty else { throw RecordingError.message("No recoverable recordings") }
                for item in items {
                    let result = try await RecordingRecovery.recover(item)
                    print("RECOVERED \(result.duration)s \(result.url.path)")
                }
                return
            }
            let seconds: Int = {
                if let index = arguments.firstIndex(of: "--seconds"), arguments.count > index + 1 { return Int(arguments[index + 1]) ?? 12 }
                return 12
            }()
            let crash = arguments.contains("--crash")
            let frameLimit = (seconds + (crash ? 2 : 0)) * 30
            let portrait = arguments.contains("--portrait")
            let fullHD = arguments.contains("--1080")
            let realTime = arguments.contains("--realtime")
            let width = fullHD ? 1920 : 640, height = fullHD ? 1080 : 360
            var options = RecordingOptions()
            options.aspect = portrait ? .portrait : .landscape
            options.includeAudio = !arguments.contains("--silent")
            options.enhanceVoice = !arguments.contains("--raw-audio")
            if let index = arguments.firstIndex(of: "--rotation"), arguments.count > index + 1,
               let angle = Int(arguments[index + 1]), let rotation = CameraRotation(rawValue: angle) { options.rotation = rotation }
            options.mirrorOutput = arguments.contains("--mirror")
            let patterned = arguments.contains("--pattern")
            let writer = try RecordingWriter(folder: folder, source: CGSize(width: width, height: height),
                                              options: options, realTime: realTime, fragmentSeconds: 2)
            let context = CIContext(options: [.cacheIntermediates: false])
            let buffer = try makePixelBuffer(width: width, height: height)
            let started = Date()
            var maxRSS: Int64 = 0
            var videoFrame = 0, audioFrame = options.includeAudio ? 0 : frameLimit
            var lastProgress = Date()
            while videoFrame < frameLimit || audioFrame < frameLimit {
                var progressed = false
                try autoreleasepool {
                    guard writer.writer.status == .writing else {
                        throw writer.writer.error ?? RecordingError.message("Writer stopped at video=\(videoFrame), audio=\(audioFrame)")
                    }
                    // Each track progresses independently. Waiting for one track while withholding
                    // the other deadlocks AVAssetWriter's fragment interleaving at some resolutions.
                    if videoFrame < frameLimit, writer.videoReady,
                       !realTime || Date().timeIntervalSince(started) >= Double(videoFrame) / 30 {
                        let time = CMTime(value: Int64(videoFrame), timescale: 30)
                        let image = patterned ? quadrantImage(width: width, height: height) : CIImage(color: CIColor(red: 0.15 + Double(videoFrame % 30) / 90, green: 0.35, blue: 0.6))
                            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
                        context.render(image, to: buffer)
                        guard try writer.appendVideo(buffer, at: time) else { throw RecordingError.message("Unexpected video backpressure") }
                        videoFrame += 1; progressed = true
                        if videoFrame == frameLimit { writer.markVideoFinished() }
                    }
                    if audioFrame < frameLimit, videoFrame > 0, writer.audioReady,
                       !realTime || Date().timeIntervalSince(started) >= Double(audioFrame) / 30 {
                        guard try writer.appendAudio(makeAudio(frame: audioFrame)) else { throw RecordingError.message("Audio was not appended") }
                        audioFrame += 1; progressed = true
                        if audioFrame == frameLimit { writer.markAudioFinished() }
                    }
                }
                if progressed { lastProgress = Date() }
                else {
                    guard Date().timeIntervalSince(lastProgress) < 10 else {
                        throw RecordingError.message("Encoder stalled at video=\(videoFrame), audio=\(audioFrame): \(String(describing: writer.writer.error))")
                    }
                    usleep(1_000)
                }
                if videoFrame % 300 == 0 {
                    var usage = rusage()
                    getrusage(RUSAGE_SELF, &usage)
                    maxRSS = max(maxRSS, Int64(usage.ru_maxrss))
                }
                if crash, videoFrame >= seconds * 30, audioFrame >= seconds * 30 {
                    print("INTERRUPTED \(writer.partialURL.path)")
                    fflush(stdout)
                    // End neither track and bypass all deinitializers, as on a process crash.
                    _exit(0)
                }
            }
            let result = try await writer.finish()
            guard result.audioProcessingWarning == nil else {
                throw RecordingError.message(result.audioProcessingWarning!)
            }
            guard result.voiceProcessed == (options.includeAudio && options.enhanceVoice) else {
                throw RecordingError.message("Voice processing was unexpectedly skipped or enabled")
            }
            var finalUsage = rusage()
            getrusage(RUSAGE_SELF, &finalUsage)
            maxRSS = max(maxRSS, Int64(finalUsage.ru_maxrss))
            guard abs(result.duration - Double(seconds)) < 0.2 else { throw RecordingError.message("Duration mismatch \(result.duration)") }
            guard RecordingRecovery.find(in: folder).isEmpty else { throw RecordingError.message("Completed journal was not removed") }
            if patterned { try validatePattern(result, rotation: options.rotation, mirrored: options.mirrorOutput) }
            print("PASS \(result.url.path)")
            print("duration=\(result.duration) size=\(Int(result.size.width))x\(Int(result.size.height)) bytes=\(result.bytes) wall=\(Date().timeIntervalSince(started))s maxRSS=\(maxRSS)")
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    static func quadrantImage(width: Int, height: Int) -> CIImage {
        let colors: [CIColor] = [.red, .green, .blue, .yellow]
        var image = CIImage.empty()
        for (index, color) in colors.enumerated() {
            let rect = CGRect(x: index % 2 * width / 2, y: index / 2 * height / 2, width: width / 2, height: height / 2)
            image = CIImage(color: color).cropped(to: rect).composited(over: image)
        }
        return image
    }
    static func validatePattern(_ result: RecordingResult, rotation: CameraRotation, mirrored: Bool) throws {
        let colors: [[Double]] = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 0]]
        let order: [CameraRotation: [Int]] = [.none: [0, 1, 2, 3], .clockwise90: [1, 3, 0, 2], .halfTurn: [3, 2, 1, 0], .clockwise270: [2, 0, 3, 1]]
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: result.url))
        generator.appliesPreferredTrackTransform = true
        let context = CIContext()
        for seconds in [0.0, max(0, result.duration - 0.1)] {
            let frame = try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
            let image = CIImage(cgImage: frame)
            for index in 0..<4 {
                let x = CGFloat(frame.width) * (index % 2 == 0 ? 0.25 : 0.75)
                let y = CGFloat(frame.height) * (index / 2 == 0 ? 0.25 : 0.75)
                var pixel = [UInt8](repeating: 0, count: 4)
                context.render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                let expected = colors[order[rotation]![mirrored ? index ^ 1 : index]]
                guard (0..<3).allSatisfy({ abs(Double(pixel[$0]) - expected[$0]) < 30 }) else {
                    throw RecordingError.message("Rotated MP4 pixel mismatch: angle=\(rotation.rawValue), mirror=\(mirrored), corner=\(index), got=\(pixel), expected=\(expected)")
                }
            }
        }
        print("PATTERN PASS rotation=\(rotation.rawValue) mirror=\(mirrored)")
    }
    static func makePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw RecordingError.message("Pixel buffer allocation failed") }
        return buffer
    }
    static func makeAudio(frame: Int) throws -> CMSampleBuffer {
        let sampleCount = 1600 // 48,000 Hz / 30 video fps
        var samples = [Float](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            samples[i] = Float(sin(Double(frame * sampleCount + i) * 2 * .pi * 440 / 48_000) * 0.15)
        }
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var description: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description) == noErr,
              let description else { throw RecordingError.message("Audio format failed") }
        var block: CMBlockBuffer?
        let bytes = samples.count * MemoryLayout<Float>.size
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0,
            blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { throw RecordingError.message("Audio memory failed") }
        samples.withUnsafeBytes { pointer in _ = CMBlockBufferReplaceDataBytes(with: pointer.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: Int64(frame * sampleCount), timescale: 48_000), decodeTimeStamp: .invalid)
        var sampleSize = 4
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: description,
            sampleCount: sampleCount, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw RecordingError.message("Audio sample failed \(status)") }
        return sample
    }
}
