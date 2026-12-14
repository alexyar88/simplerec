import Foundation
import SimpleRecCore

enum PreviewPlacement: String, Codable, CaseIterable, Identifiable {
    case above, beside, behind, free
    var id: String { rawValue }
    var title: String {
        switch self { case .above: return "Над текстом"; case .beside: return "Рядом со строкой"; case .behind: return "За текстом"; case .free: return "Свободно" }
    }
}

struct ReadingLayout: Codable, Equatable {
    var placement: PreviewPlacement = .above
    var previewSize = 64.0
    var opacity = 1.0
    var previewX = 0.5
    var previewY = 0.05
    var textX = 0.5
    var textY = 0.22
    var cameraAlignment = 0.5
    var fontSize = 34.0
    var columnWidth = 440.0
    // Optional for decoding layouts saved before resizable text areas were introduced.
    var textAreaHeight: Double?
    var showPreview = true
    var previewLocked = false
    var moveTogether = false

    init() {}
    private enum CodingKeys: String, CodingKey {
        case placement, previewSize, opacity, previewX, previewY, textX, textY, cameraAlignment
        case fontSize, columnWidth, textAreaHeight, showPreview, previewLocked, moveTogether
    }
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        placement = values.value(.placement, default: placement)
        previewSize = values.value(.previewSize, default: previewSize).clamped(to: 48...720)
        opacity = values.value(.opacity, default: opacity).clamped(to: 0.15...1)
        previewX = values.value(.previewX, default: previewX).clamped(to: 0...1)
        previewY = values.value(.previewY, default: previewY).clamped(to: 0...1)
        textX = values.value(.textX, default: textX).clamped(to: 0...1)
        textY = values.value(.textY, default: textY).clamped(to: 0...1)
        cameraAlignment = values.value(.cameraAlignment, default: cameraAlignment).clamped(to: 0...1)
        fontSize = values.value(.fontSize, default: fontSize).clamped(to: 14...64)
        columnWidth = values.value(.columnWidth, default: columnWidth).clamped(to: 240...2400)
        textAreaHeight = (try? values.decode(Double.self, forKey: .textAreaHeight))?.clamped(to: 120...2400)
        showPreview = values.value(.showPreview, default: showPreview)
        previewLocked = values.value(.previewLocked, default: previewLocked)
        moveTogether = false
    }
}

struct AppSettings: Codable {
    var script = ""
    var recording = RecordingOptions()
    var cameraID = ""
    var microphoneID = ""
    var folderPath = ""
    var folderBookmark: Data?
    var autoScroll = true
    var speed = 130.0
    var countdown = 3
    // Read only during migration from versions with separate preview/file mirroring.
    var mirrorPreview: Bool?
    var cameraProfiles: [String: CameraProfile]?
    var layout = ReadingLayout()
    var layouts: [String: ReadingLayout] = [:]
    // Optional so versions 1.0–1.1 migrate without losing scripts or recording settings.
    var workspace: WorkspaceSettings?

    init() {}
    private enum CodingKeys: String, CodingKey {
        case script, recording, cameraID, microphoneID, folderPath, folderBookmark, autoScroll, speed, countdown
        case mirrorPreview, cameraProfiles, layout, layouts, workspace
    }
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // A missing or malformed preference must never discard unrelated user text.
        script = values.value(.script, default: script)
        recording = values.value(.recording, default: recording)
        cameraID = values.value(.cameraID, default: cameraID)
        microphoneID = values.value(.microphoneID, default: microphoneID)
        folderPath = values.value(.folderPath, default: folderPath)
        folderBookmark = try? values.decode(Data.self, forKey: .folderBookmark)
        autoScroll = values.value(.autoScroll, default: autoScroll)
        speed = values.value(.speed, default: speed).clamped(to: 40...260)
        countdown = values.value(.countdown, default: countdown)
        if ![0, 3, 5, 10].contains(countdown) { countdown = 3 }
        mirrorPreview = try? values.decode(Bool.self, forKey: .mirrorPreview)
        cameraProfiles = try? values.decode([String: CameraProfile].self, forKey: .cameraProfiles)
        layout = values.value(.layout, default: layout)
        layouts = values.value(.layouts, default: layouts)
        workspace = try? values.decode(WorkspaceSettings.self, forKey: .workspace)
    }

    mutating func prepareCameraProfiles() {
        if cameraProfiles == nil {
            // Keep the image the user last saw; the MP4 now uses that same image.
            if let mirrorPreview { recording.mirrorOutput = mirrorPreview }
            cameraProfiles = [:]
        } else if let profile = cameraProfiles?[cameraID] {
            profile.apply(profile.selectedAspect, to: &recording)
        }
        mirrorPreview = nil
        rememberCurrentCamera()
    }

    mutating func rememberCurrentCamera() {
        guard !cameraID.isEmpty else { return }
        cameraProfiles?[cameraID, default: CameraProfile()].remember(recording)
    }
}

struct CameraProfile: Codable {
    private(set) var selectedAspect = RecordingOptions().aspect
    private var portrait = CameraSettings()
    private var landscape = CameraSettings()

    init(_ options: RecordingOptions = RecordingOptions()) { remember(options) }

    private enum CodingKeys: String, CodingKey { case selectedAspect = "aspect", portrait, landscape }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        selectedAspect = values.value(.selectedAspect, default: selectedAspect)
        if values.contains(.portrait) || values.contains(.landscape) {
            portrait = values.value(.portrait, default: portrait)
            landscape = values.value(.landscape, default: landscape)
        } else {
            // Older profiles stored a single image together with its output aspect.
            self[selectedAspect] = try CameraSettings(from: decoder)
        }
    }

    private subscript(aspect: VideoAspect) -> CameraSettings {
        get { aspect == .portrait ? portrait : landscape }
        set {
            switch aspect {
            case .portrait: portrait = newValue
            case .landscape: landscape = newValue
            }
        }
    }

    mutating func remember(_ options: RecordingOptions) {
        selectedAspect = options.aspect
        self[selectedAspect] = CameraSettings(options)
    }

    func apply(_ aspect: VideoAspect, to options: inout RecordingOptions) {
        options.aspect = aspect
        self[aspect].apply(to: &options)
    }
}

/// Only image adjustments belong to a camera. Audio, quality and destination stay shared.
struct CameraSettings: Codable, Equatable {
    var rotation: CameraRotation
    var mirrored: Bool
    var cropX: Double
    var cropY: Double
    var zoom: Double

    init(_ options: RecordingOptions = RecordingOptions()) {
        rotation = options.rotation; mirrored = options.mirrorOutput
        cropX = options.cropX; cropY = options.cropY; zoom = options.zoom
    }

    func apply(to options: inout RecordingOptions) {
        options.rotation = rotation; options.mirrorOutput = mirrored
        options.cropX = cropX.clamped(to: 0...1); options.cropY = cropY.clamped(to: 0...1); options.zoom = zoom.clamped(to: 1...2)
    }
}

struct SavedWindowFrame: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    init(_ rect: CGRect) { x = rect.minX; y = rect.minY; width = rect.width; height = rect.height }
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct WorkspaceSettings: Codable, Equatable {
    var showPrompter = true
    var showPreview = true
    var showPreviewGrid = true
    var prompterBackground = 0.88
    var previewOpacity = 1.0
    var prompterFrame: SavedWindowFrame?
    var previewFrame: SavedWindowFrame?
    var controlsFrame: SavedWindowFrame?

    init() {}
    private enum CodingKeys: String, CodingKey {
        case showPrompter, showPreview, showPreviewGrid, prompterBackground, previewOpacity, prompterFrame, previewFrame, controlsFrame
    }
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        showPrompter = values.value(.showPrompter, default: showPrompter)
        showPreview = values.value(.showPreview, default: showPreview)
        showPreviewGrid = values.value(.showPreviewGrid, default: showPreviewGrid)
        prompterBackground = values.value(.prompterBackground, default: prompterBackground).clamped(to: 0...1)
        previewOpacity = values.value(.previewOpacity, default: previewOpacity).clamped(to: 0.15...1)
        prompterFrame = try? values.decode(SavedWindowFrame.self, forKey: .prompterFrame)
        previewFrame = try? values.decode(SavedWindowFrame.self, forKey: .previewFrame)
        controlsFrame = try? values.decode(SavedWindowFrame.self, forKey: .controlsFrame)
    }
}

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, default fallback: T) -> T {
        (try? decode(T.self, forKey: key)) ?? fallback
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        isFinite ? min(range.upperBound, max(range.lowerBound, self)) : range.lowerBound
    }
}

enum ScriptText {
    static func wordCountLabel(_ count: Int) -> String {
        let suffix: String
        if (11...14).contains(count % 100) { suffix = "слов" }
        else {
            switch count % 10 {
            case 1: suffix = "слово"
            case 2...4: suffix = "слова"
            default: suffix = "слов"
            }
        }
        return "\(count) \(suffix)"
    }
    static func wordCount(_ text: String) -> Int {
        let spoken = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        return spoken.split { $0.isWhitespace || $0.isNewline }.count
    }
}
