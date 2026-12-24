import Accelerate
import AVFoundation
import Foundation
import os
import WhisperKit

private let log = Logger(subsystem: "AudioCapture", category: "SessionTranscriber")

enum RecordingTrack: String, CaseIterable {
    case system
    case microphone

    var title: String {
        switch self {
        case .system: "System audio"
        case .microphone: "Microphone"
        }
    }

    func audioURL(in session: URL) -> URL {
        session.appendingPathComponent(rawValue + ".caf")
    }

    func transcriptURL(in session: URL) -> URL {
        session.appendingPathComponent(rawValue + ".txt")
    }
}

struct TranscriptionSummary {
    var savedCount = 0
    var errors: [String] = []
    var microphoneText: String?
}

enum WhisperModelChoice: String, CaseIterable, Identifiable {
    case bundledBase = "openai_whisper-base"
    case small = "openai_whisper-small"
    case distilLargeV3 = "distil-whisper_distil-large-v3"
    case largeV3Turbo = "openai_whisper-large-v3-turbo"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bundledBase: "Whisper Base (Bundled · Offline)"
        case .small: "Whisper Small (~500 MB)"
        case .distilLargeV3: "Distil Large v3 (English only · ~1.5 GB)"
        case .largeV3Turbo: "Whisper Large v3 Turbo (~630 MB)"
        }
    }

    /// Folder name in argmaxinc/whisperkit-coreml. Raw values are saved in preferences, so they stay fixed.
    var modelFolder: String {
        switch self {
        case .largeV3Turbo: "openai_whisper-large-v3-v20240930_626MB"
        default: rawValue
        }
    }

    var isBundled: Bool { self == .bundledBase }
}

struct TranscriptionLanguage: Hashable, Identifiable {
    let code: String

    var id: String { code }
    var name: String { Locale.current.localizedString(forLanguageCode: code) ?? code }

    init?(code: String) {
        guard Constants.languages.values.contains(code) else { return nil }
        self.code = code
    }

    static let all = Set(Constants.languages.values)
        .compactMap(TranscriptionLanguage.init(code:))
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

actor SessionTranscriber {
    private let resources: URL?
    private var pipeline: WhisperKit?
    private var loadedModelChoice: WhisperModelChoice?

    init(resources: URL? = Bundle.main.resourceURL?.appending(path: "WhisperKit")) {
        self.resources = resources
    }

    func transcribe(
        session: URL,
        modelChoice: WhisperModelChoice = .bundledBase,
        language: TranscriptionLanguage? = nil,
        progress: @MainActor @Sendable (String) -> Void
    ) async throws -> TranscriptionSummary {
        let tracks = RecordingTrack.allCases.filter { track in
            let values = try? track.audioURL(in: session).resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile == true
        }
        guard !tracks.isEmpty else {
            throw CaptureError("Choose a session folder containing system.caf or microphone.caf.")
        }
        let pending = tracks.filter { !FileManager.default.fileExists(atPath: $0.transcriptURL(in: session).path) }
        guard !pending.isEmpty else {
            log.info("Session already fully transcribed: \(session.lastPathComponent)")
            return TranscriptionSummary()
        }

        log.info("Starting transcription for \(session.lastPathComponent) (\(pending.count) track(s) pending, model=\(modelChoice.rawValue))")
        await progress(modelChoice.isBundled ? "Preparing Whisper Base model…" : "Preparing \(modelChoice.displayName)…")
        let pipeline = try await prepareModel(choice: modelChoice)
        let inputOptions = AudioInputOptions(audioLoadingMode: .incremental)
        let decodingOptions = Self.decodingOptions(model: modelChoice, language: language)

        var summary = TranscriptionSummary()
        for track in pending {
            try Task.checkCancellation()
            await progress("Transcribing \(track.title.lowercased())…")
            do {
                // Whisper invents words such as "you" when given pure silence.
                let results = try Self.hasSignal(track.audioURL(in: session)) ? await pipeline.transcribe(
                    audioPath: track.audioURL(in: session).path,
                    audioInputOptions: inputOptions,
                    decodeOptions: decodingOptions
                ) : []
                try Task.checkCancellation()
                let speech = results.flatMap(\.segments).compactMap { segment -> (start: Float, text: String)? in
                    let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, !Self.isSilenceMarker(text) else { return nil }
                    return (start: segment.start, text: text)
                }
                let lines = speech.map { "[\(timestamp($0.start))] \($0.text)" }
                let text = lines.isEmpty ? "No speech detected.\n" : lines.joined(separator: "\n") + "\n"

                // Move a complete file into place without replacing an existing transcript.
                let temporary = session.appendingPathComponent(".\(UUID().uuidString).transcript")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try text.write(to: temporary, atomically: true, encoding: .utf8)
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: temporary, to: track.transcriptURL(in: session))
                summary.savedCount += 1
                log.info("Saved transcript for \(track.title.lowercased()) in \(session.lastPathComponent)")
                if track == .microphone {
                    summary.microphoneText = speech.map(\.text).joined(separator: " ")
                }
            } catch {
                try Task.checkCancellation()
                log.error("\(track.title) transcription failed: \(error.localizedDescription)")
                summary.errors.append("\(track.title) transcription failed. \(error.localizedDescription)")
            }
        }
        log.info("Finished transcription for \(session.lastPathComponent): \(summary.savedCount) saved, \(summary.errors.count) errors")
        return summary
    }

    static func decodingOptions(model: WhisperModelChoice, language: TranscriptionLanguage?) -> DecodingOptions {
        // Distil Large v3 was only trained on English.
        let code = switch (model, language?.code) {
        case (.distilLargeV3, _): "en"
        // Only Large v3 has a Cantonese token. WhisperKit would fall back to English without it.
        case (.bundledBase, "yue"), (.small, "yue"): "zh"
        case (_, let code): code
        }
        return DecodingOptions(
            language: code,
            detectLanguage: code == nil,
            skipSpecialTokens: true,
            chunkingStrategy: .vad
        )
    }

    /// Whether any sample is louder than about -80 dBFS. Stops at the first one.
    static func hasSignal(_ url: URL) throws -> Bool {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return true }
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            for channel in 0..<Int(buffer.format.channelCount) {
                var peak: Float = 0
                vDSP_maxmgv(channels[channel], 1, &peak, vDSP_Length(buffer.frameLength))
                if peak > 0.0001 { return true }
            }
        }
        return false
    }

    /// Whisper writes markers such as "[BLANK_AUDIO]" or "(silence)" for quiet passages.
    static func isSilenceMarker(_ text: String) -> Bool {
        text.wholeMatch(of: /(?i)[\[(]\s*(blank[_ ]audio|silence)\s*[\])]/) != nil
    }

    private func prepareModel(choice: WhisperModelChoice) async throws -> WhisperKit {
        if let pipeline, loadedModelChoice == choice { return pipeline }
        try Task.checkCancellation()

        #if arch(x86_64)
        let compute = ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly,
                                          textDecoderCompute: .cpuOnly)
        #else
        let compute = ModelComputeOptions()
        #endif

        if choice.isBundled {
            guard let resources else {
                throw CaptureError("Whisper Base files are missing. Extract a fresh copy of Audio Capture.")
            }
            let modelFolder = resources.appending(path: "models/argmaxinc/whisperkit-coreml/openai_whisper-base")
            let tokenizerFolder = resources.appending(path: "models/openai/whisper-base")
            let tokenizerFiles = ["tokenizer.json", "tokenizer_config.json"]
            guard tokenizerFiles.allSatisfy({
                FileManager.default.fileExists(atPath: tokenizerFolder.appending(path: $0).path)
            }) else {
                throw CaptureError("Whisper Base tokenizer files are missing. Extract a fresh copy of Audio Capture.")
            }

            do {
                log.info("Loading WhisperKit model from \(modelFolder.lastPathComponent)...")
                let loaded = try await WhisperKit(WhisperKitConfig(
                    modelFolder: modelFolder.path,
                    tokenizerFolder: tokenizerFolder,
                    computeOptions: compute,
                    verbose: false,
                    load: true,
                    download: false
                ))
                try Task.checkCancellation()
                pipeline = loaded
                loadedModelChoice = choice
                log.info("WhisperKit model ready")
                return loaded
            } catch {
                try Task.checkCancellation()
                log.error("WhisperKit model loading failed: \(error.localizedDescription)")
                throw CaptureError("Could not load the bundled Whisper Base files. \(error.localizedDescription)")
            }
        } else {
            do {
                log.info("Loading/downloading WhisperKit model \(choice.rawValue)...")
                let loaded = try await WhisperKit(WhisperKitConfig(
                    model: choice.modelFolder,
                    computeOptions: compute,
                    verbose: false,
                    load: true,
                    download: true
                ))
                try Task.checkCancellation()
                pipeline = loaded
                loadedModelChoice = choice
                log.info("WhisperKit model \(choice.rawValue) ready")
                return loaded
            } catch {
                try Task.checkCancellation()
                log.error("WhisperKit model \(choice.rawValue) loading failed: \(error.localizedDescription)")
                throw CaptureError("Could not load \(choice.displayName). Check your internet connection or switch to Whisper Base (Bundled). \(error.localizedDescription)")
            }
        }
    }

    private func timestamp(_ offset: Float) -> String {
        let seconds = Int64(offset.isFinite ? max(0, offset) : 0)
        return String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}
