import Foundation

enum RecordingFinalization {
    /// The original and journal stay recoverable until a checked replacement has
    /// its final name. Processing failure publishes the checked original instead.
    static func save(source: URL, to destination: URL, includesAudio: Bool, enhanceVoice: Bool,
                     progress: @escaping @Sendable (Double) -> Void,
                     process: (URL, URL, @escaping @Sendable (Double) -> Void) async throws -> Void = {
                         try await VoiceProcessing.process($0, to: $1, progress: $2)
                     }) async throws -> RecordingResult {
        let originalInfo = try await MediaValidation.inspect(source, requiresAudio: includesAudio)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw RecordingError.message("Файл с таким именем уже существует. Исходная запись сохранена.")
        }
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".simplerec-voice-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var ready = source
        var info = originalInfo
        var warning: String?
        if includesAudio && enhanceVoice {
            progress(0)
            do {
                try await process(source, temporary, progress)
                let processedInfo = try await MediaValidation.inspect(temporary, requiresAudio: true)
                guard abs(processedInfo.duration - originalInfo.duration) < 0.1,
                      processedInfo.size == originalInfo.size else {
                    throw RecordingError.message("Обработанный файл не совпадает с исходной записью.")
                }
                ready = temporary; info = processedInfo
            } catch {
                warning = "Видео сохранено с исходным звуком. Не удалось выровнять громкость: \(error.localizedDescription)"
            }
        }
        try FileManager.default.moveItem(at: ready, to: destination)
        // Never remove the only complete recording, even if promotion fails.
        if ready != source { try? FileManager.default.removeItem(at: source) }
        return RecordingResult(url: destination, duration: info.duration, bytes: FileSpace.bytes(at: destination),
                               size: info.size, voiceProcessed: ready != source, audioProcessingWarning: warning)
    }
}
