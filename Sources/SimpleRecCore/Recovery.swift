import Foundation
import AVFoundation

public struct RecoverableRecording: Identifiable, Sendable {
    public let manifest: RecordingManifest
    public let folder: URL
    public var id: UUID { manifest.id }
    public var source: URL { folder.appendingPathComponent(manifest.partialName) }
    /// Captured by the folder scan; rendering a recovery list never performs disk I/O.
    public let bytes: Int64
}

public enum RecordingRecovery {
    public static func find(in folder: URL) -> [RecoverableRecording] {
        (try? scan(in: folder)) ?? []
    }
    public static func scan(in folder: URL) throws -> [RecoverableRecording] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return files.filter { $0.lastPathComponent.hasPrefix(".simplerec-") && $0.pathExtension == "json" }.compactMap { journal in
            guard let data = try? Data(contentsOf: journal), let manifest = try? JSONDecoder().decode(RecordingManifest.self, from: data),
                  safeName(manifest.partialName), safeName(manifest.finalName),
                  journal.lastPathComponent == manifest.journalURL(in: folder).lastPathComponent,
                  FileManager.default.fileExists(atPath: folder.appendingPathComponent(manifest.partialName).path) else { return nil }
            return RecoverableRecording(manifest: manifest, folder: folder,
                                        bytes: FileSpace.bytes(at: folder.appendingPathComponent(manifest.partialName)))
        }.sorted { $0.manifest.created > $1.manifest.created }
    }
    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\\") && name != "." && name != ".."
    }
    public static func recover(_ item: RecoverableRecording,
                               audioProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> RecordingResult {
        let asset = AVURLAsset(url: item.source)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw RecordingError.message("В этой записи ещё нет завершённого фрагмента. Исходные данные оставлены в папке.")
        }
        let suffix = UUID().uuidString.prefix(8)
        let output = item.folder.appendingPathComponent("Восстановлено_\(item.manifest.finalName.dropLast(4))_\(suffix).mp4")
        let temporary = item.folder.appendingPathComponent(".simplerec-recovery-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        exporter.outputURL = temporary
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = false
        // A crash can leave audio fragments ahead of video. Export only their common
        // playable interval; otherwise the recovered movie ends on missing video frames.
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingError.message("В незавершённом файле пока нет доступных видеокадров.")
        }
        var end = CMTimeRangeGetEnd(try await video.load(.timeRange))
        if item.manifest.includesAudio {
            guard let audio = try await asset.loadTracks(withMediaType: .audio).first else {
                throw RecordingError.message("В незавершённом файле пока нет звуковой дорожки.")
            }
            end = CMTimeMinimum(end, CMTimeRangeGetEnd(try await audio.load(.timeRange)))
        }
        guard end.isNumeric, end > .zero else {
            throw RecordingError.message("В файле пока нет завершённого фрагмента для восстановления.")
        }
        exporter.timeRange = CMTimeRange(start: .zero, duration: end)
        await withCheckedContinuation { continuation in exporter.exportAsynchronously { continuation.resume() } }
        guard exporter.status == .completed else {
            // Incomplete recovery output is ours, source and journal always remain.
            throw exporter.error ?? RecordingError.message("Не удалось восстановить запись. Исходные данные оставлены в папке.")
        }
        let result = try await Task.detached(priority: .userInitiated) {
            try await RecordingFinalization.save(source: temporary, to: output, includesAudio: item.manifest.includesAudio,
                enhanceVoice: item.manifest.enhanceVoice == true, progress: audioProgress)
        }.value
        // Remove only the manifest after verified recovery; retain the source until user cleans it explicitly.
        try? FileManager.default.removeItem(at: item.manifest.journalURL(in: item.folder))
        return result
    }
}
