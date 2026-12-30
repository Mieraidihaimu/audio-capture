import Accelerate
import AudioToolbox
import AVFoundation
import Foundation
import os
import TinyASR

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

struct TinyASRModelChoice: Hashable {
    let pack: String
    let languages: [String]

    private init(_ pack: String, _ languages: String...) {
        self.pack = pack
        self.languages = languages.isEmpty ? [pack] : languages
    }

    // A pack can contain several decoders. Use one pack per selectable language.
    static let all: [Self] = [
        .init("en-ru-uk", "en", "ru", "uk"),
        .init("en-es-it-pt", "es", "it", "pt"),
        .init("en-km", "km"),
        .init("fr-de", "fr", "de"),
        .init("bg-sr-hr-bs-sl-mk", "bg", "sr", "hr", "bs", "sl", "mk"),
        .init("gu-bn-pa-si-or-as", "gu", "bn", "pa", "si", "or", "as"),
        .init("hi-mr-ur", "hi", "mr", "ur"),
        .init("hu-fi-et", "hu", "fi", "et"),
        .init("id-ms", "id", "ms"),
        .init("ka-hy", "ka", "hy"),
        .init("kk-ky", "kk", "ky"),
        .init("ku", "ku", "ckb"),
        .init("lt-lv", "lt", "lv"),
        .init("nl-sv-no-da-is-af", "nl", "sv", "nb", "nn", "da", "is", "af"),
        .init("pl-cs-sk", "pl", "cs", "sk"),
        .init("ro-sq", "ro", "sq"),
        .init("ta-te-kn-ml", "ta", "te", "kn", "ml"),
        .init("th-lo", "th", "lo"),
        .init("tr-az", "tr", "az"),
        .init("tt-ba", "tt", "ba"),
        .init("am"), .init("ar"), .init("be"), .init("el"), .init("fa"),
        .init("he"), .init("ja"), .init("ko"), .init("mn"), .init("my"),
        .init("tg"), .init("tk"), .init("uz"), .init("vi"), .init("yue"), .init("zh")
    ]
}

struct TranscriptionLanguage: Hashable, Identifiable {
    let code: String
    let model: TinyASRModelChoice

    var id: String { code }
    var name: String { Locale.current.localizedString(forLanguageCode: code) ?? code }

    var decoderCode: String {
        switch code {
        case "zh": "zh-Hans"
        case "uz": "uz-Latn"
        case "nb": "no-Bokmål"
        case "nn": "no-Nynorsk"
        case "ku": "ku-Kurmanji"
        case "ckb": "ku-Sorani"
        default: code
        }
    }

    init?(code: String) {
        let code = code == "no" ? "nb" : code
        guard let model = TinyASRModelChoice.all.first(where: { $0.languages.contains(code) }) else { return nil }
        self.code = code
        self.model = model
    }

    static let english = TranscriptionLanguage(code: "en")!
    static let all = TinyASRModelChoice.all.flatMap(\.languages)
        .compactMap(TranscriptionLanguage.init(code:))
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

actor SessionTranscriber {
    private let resources: URL?
    private var loaded: (choice: TinyASRModelChoice, model: TinyASR.Model)?

    init(resources: URL? = Bundle.main.resourceURL?.appending(path: "TinyASR")) {
        self.resources = resources
    }

    func transcribe(
        session: URL,
        modelChoice: TinyASRModelChoice? = nil,
        language: TranscriptionLanguage? = nil,
        progress: @MainActor @Sendable (String) -> Void
    ) async throws -> TranscriptionSummary {
        try Task.checkCancellation()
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

        let language = language ?? .english
        let choice = modelChoice ?? language.model
        await progress("Preparing TinyASR for \(language.name)…")

        var summary = TranscriptionSummary()
        for track in pending {
            try Task.checkCancellation()
            await progress("Transcribing \(track.title.lowercased())…")
            do {
                let url = track.audioURL(in: session)
                let words: [Word]
                if try Self.hasSignal(url) {
                    let model = try prepareModel(choice)
                    try Task.checkCancellation()
                    let recognizer = try model.makeFileRecognizer(language: language.decoderCode)
                    words = try Self.recognize(url, with: recognizer)
                } else {
                    words = []
                }
                try Task.checkCancellation()
                let transcript = Self.format(words)

                // Move a complete file into place without replacing an existing transcript.
                let temporary = session.appendingPathComponent(".\(UUID().uuidString).transcript")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try transcript.lines.write(to: temporary, atomically: true, encoding: .utf8)
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: temporary, to: track.transcriptURL(in: session))
                summary.savedCount += 1
                log.info("Saved transcript for \(track.title.lowercased()) in \(session.lastPathComponent)")
                if track == .microphone {
                    summary.microphoneText = transcript.plain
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

    /// Whether any sample is louder than about -80 dBFS. Stops at the first one.
    static func hasSignal(_ url: URL) throws -> Bool {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return true }
        while file.framePosition < file.length {
            try Task.checkCancellation()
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

    static func isSilenceMarker(_ text: String) -> Bool {
        text.wholeMatch(of: /(?i)[\[(]\s*(blank[_ ]audio|silence)\s*[\])]/) != nil
    }

    private func prepareModel(_ choice: TinyASRModelChoice) throws -> TinyASR.Model {
        if let loaded, loaded.choice == choice { return loaded.model }
        guard let resources else { throw CaptureError("Missing TinyASR resources.") }
        let model = try TinyASR.Model(
            asrURL: resources.appending(path: choice.pack + ".tzf"),
            vadURL: resources.appending(path: "silero_vad.onnx"),
            threads: 4
        )
        loaded = (choice, model)
        return model
    }

    // Feed bounded chunks so cancellation can interrupt long recordings between native calls.
    private static func recognize(_ url: URL, with recognizer: FileRecognizer) throws -> [Word] {
        var handle: ExtAudioFileRef?
        try checkAudio(ExtAudioFileOpenURL(url as CFURL, &handle), "Opening audio")
        guard let file = handle else { throw CaptureError("Could not open audio.") }
        defer { ExtAudioFileDispose(file) }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let samples = buffer.floatChannelData?[0] else {
            throw CaptureError("Could not allocate TinyASR audio buffer.")
        }
        try checkAudio(ExtAudioFileSetProperty(
            file, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), format.streamDescription
        ), "Converting audio for TinyASR")

        var words: [Word] = []
        while true {
            try Task.checkCancellation()
            var frames = buffer.frameCapacity
            buffer.frameLength = frames
            try checkAudio(ExtAudioFileRead(file, &frames, buffer.mutableAudioBufferList), "Reading audio")
            guard frames > 0 else { break }
            let pcm = UnsafeBufferPointer(start: samples, count: Int(frames)).map {
                $0.isFinite ? min(1, max(-1, $0)) : 0
            }
            words += try recognizer.push(pcm)
        }
        words += try recognizer.finish()
        return words
    }

    static func format(_ words: [Word]) -> (lines: String, plain: String) {
        var lines: [String] = []
        var speech: [Word] = []
        var phrase: [Word] = []
        func flush() {
            let text = Word.render(phrase).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = phrase.first, !text.isEmpty, !isSilenceMarker(text) else { return }
            lines.append("[\(timestamp(first.start))] \(text)")
            speech += phrase
        }
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !isSilenceMarker(text) else { continue }
            if let first = phrase.first, let previous = phrase.last,
               word.start - previous.end >= 0.8 || word.start - first.start >= 10 {
                flush()
                phrase.removeAll(keepingCapacity: true)
            }
            phrase.append(word)
        }
        flush()
        let linesText = lines.isEmpty ? "No speech detected.\n" : lines.joined(separator: "\n") + "\n"
        return (linesText, Word.render(speech).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func timestamp(_ offset: Double) -> String {
        let seconds = Int64(offset.isFinite ? max(0, offset) : 0)
        return String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
    }
}
