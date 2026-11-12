import Foundation
import CoreGraphics

public enum VideoAspect: String, Codable, CaseIterable, Identifiable, Sendable {
    case portrait, landscape
    public var id: String { rawValue }
    public var title: String { self == .portrait ? "Вертикальный · 9:16" : "Горизонтальный · 16:9" }
    public var ratio: CGFloat { self == .portrait ? 9.0 / 16.0 : 16.0 / 9.0 }
}

public enum VideoQuality: Int, Codable, CaseIterable, Identifiable, Sendable {
    case compact = 4, balanced = 6, detailed = 10
    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .compact: return "Компактный"
        case .balanced: return "Сбалансированный"
        case .detailed: return "Больше деталей"
        }
    }
    public var bitRate: Int { rawValue * 1_000_000 }
    public func estimatedBytes(minutes: Double) -> Int64 {
        Int64((Double(bitRate) + 128_000) * max(0, minutes) * 60 / 8)
    }
}

/// Clockwise rotation in the final image. Coordinates below use Core Image's bottom-left origin.
public enum CameraRotation: Int, Codable, CaseIterable, Sendable {
    case none = 0, clockwise90 = 90, halfTurn = 180, clockwise270 = 270
    public var next: CameraRotation { CameraRotation(rawValue: (rawValue + 90) % 360)! }
    public func orientedSize(_ source: CGSize) -> CGSize {
        rawValue % 180 == 0 ? source : CGSize(width: source.height, height: source.width)
    }
    public func transform(source: CGSize) -> CGAffineTransform {
        switch self {
        case .none: return .identity
        case .clockwise90: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: source.width)
        case .halfTurn: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: source.width, ty: source.height)
        case .clockwise270: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: source.height, ty: 0)
        }
    }
}

public struct RecordingOptions: Codable, Equatable, Sendable {
    public var aspect: VideoAspect = .portrait
    public var quality: VideoQuality = .compact
    public var rotation: CameraRotation = .none
    /// Relative center of the selected crop, after rotation and before mirroring.
    public var cropX: Double = 0.5
    public var cropY: Double = 0.5
    public var zoom: Double = 1
    public var mirrorOutput: Bool = false
    public var includeAudio: Bool = true
    public var enhanceVoice: Bool = true
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case aspect, quality, rotation, cropX, cropY, zoom, mirrorOutput, includeAudio, enhanceVoice
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        aspect = (try? values.decodeIfPresent(VideoAspect.self, forKey: .aspect)) ?? aspect
        quality = (try? values.decodeIfPresent(VideoQuality.self, forKey: .quality)) ?? quality
        rotation = (try? values.decodeIfPresent(CameraRotation.self, forKey: .rotation)) ?? .none
        cropX = (try? values.decodeIfPresent(Double.self, forKey: .cropX)) ?? cropX
        cropY = (try? values.decodeIfPresent(Double.self, forKey: .cropY)) ?? cropY
        zoom = (try? values.decodeIfPresent(Double.self, forKey: .zoom)) ?? zoom
        mirrorOutput = (try? values.decodeIfPresent(Bool.self, forKey: .mirrorOutput)) ?? mirrorOutput
        includeAudio = (try? values.decodeIfPresent(Bool.self, forKey: .includeAudio)) ?? includeAudio
        enhanceVoice = (try? values.decodeIfPresent(Bool.self, forKey: .enhanceVoice)) ?? enhanceVoice
        cropX = cropX.isFinite ? min(1, max(0, cropX)) : 0.5
        cropY = cropY.isFinite ? min(1, max(0, cropY)) : 0.5
        zoom = zoom.isFinite ? min(2, max(1, zoom)) : 1
    }
}

public struct CropGeometry: Equatable, Sendable {
    public let orientedSource: CGSize
    public let sourceTransform: CGAffineTransform
    public let crop: CGRect
    public let output: CGSize
    public init(source: CGSize, options: RecordingOptions) {
        let rawSource = CGSize(width: max(16, source.width), height: max(16, source.height))
        orientedSource = options.rotation.orientedSize(rawSource)
        sourceTransform = options.rotation.transform(source: rawSource)
        let width = orientedSource.width, height = orientedSource.height
        let ratio = options.aspect.ratio
        let zoom = min(3, max(1, options.zoom))
        let cropWidth = min(width, height * ratio) / zoom
        let cropHeight = cropWidth / ratio
        let x = (width - cropWidth) * min(1, max(0, options.cropX))
        let y = (height - cropHeight) * min(1, max(0, options.cropY))
        crop = CGRect(x: x, y: y, width: cropWidth, height: cropHeight)
        // Exact aspect ratio, even dimensions, never upscale. Both H.264 dimensions must be even.
        let units: CGSize = options.aspect == .portrait ? CGSize(width: 9, height: 16) : CGSize(width: 16, height: 9)
        let maxUnits = 120.0
        let scale = max(2, floor(min(cropWidth / units.width, cropHeight / units.height, maxUnits) / 2) * 2)
        output = CGSize(width: units.width * scale, height: units.height * scale)
    }
}

public enum RecordingError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

public enum FileSpace {
    public static func available(at folder: URL) -> Int64 {
        if let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage { return bytes }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: folder.path),
           let bytes = attrs[.systemFreeSize] as? NSNumber { return bytes.int64Value }
        return 0
    }
    public static func bytes(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }
    public static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let probe = folder.appendingPathComponent(".simplerec-write-test-\(UUID().uuidString)")
        do {
            try Data("SimpleRec".utf8).write(to: probe, options: .withoutOverwriting)
            try FileManager.default.removeItem(at: probe)
        } catch { throw RecordingError.message("Нет доступа к папке \(folder.path). Выберите другую папку. \(error.localizedDescription)") }
        guard available(at: folder) >= 512 * 1_024 * 1_024 else {
            throw RecordingError.message("Для начала записи нужно хотя бы 512 МБ свободного места.")
        }
    }
}
