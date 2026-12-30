import AudioToolbox
import AVFoundation
import Foundation
import Testing
import TinyASR
@testable import AudioCapture

@Suite("Permission & Transcription Settings Tests")
struct PermissionAndTranscriptionTests {

    @Test("Preflight results map to permission states")
    func testPreflightMapping() {
        #expect(SystemAudioPermission(preflightResult: 0) == .granted)
        #expect(SystemAudioPermission(preflightResult: 1) == .denied)
        #expect(SystemAudioPermission(preflightResult: 2) == .notDetermined)
        #expect(SystemAudioPermission(preflightResult: nil) == .unknown)
    }

    @Test("A track of zeros is silent until a real sample arrives")
    func testSilentTrack() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let track = try PCMTrack(url: url, format: AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        ))
        func write(_ value: Float) {
            var samples = [Float](repeating: value, count: 512)
            samples.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                track.write(&list)
            }
        }
        #expect(!track.reading.isSilent)
        write(0)
        #expect(track.reading.isSilent)
        write(0.1)
        write(0)
        #expect(!track.reading.isSilent)
        #expect(track.close() == nil)
        #expect(try SessionTranscriber.hasSignal(url))
    }

    @Test("A file of zeros has no signal")
    func testSilentFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100_000))
        buffer.frameLength = 100_000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        #expect(try !SessionTranscriber.hasSignal(url))
    }

    @Test("TinyASR language selection resolves a unique pack and native decoder")
    func testDecodingLanguage() {
        let languages = TranscriptionLanguage.all
        #expect(Set(languages.map(\.code)).count == languages.count)
        #expect(TranscriptionLanguage.english.model.pack == "en-ru-uk")
        #expect(TranscriptionLanguage(code: "de")?.model.pack == "fr-de")
        #expect(TranscriptionLanguage(code: "zh")?.decoderCode == "zh-Hans")
        #expect(TranscriptionLanguage(code: "yue")?.model.pack == "yue")
        #expect(TranscriptionLanguage(code: "no")?.decoderCode == "no-Bokmål")
        #expect(TranscriptionLanguage(code: "nope") == nil)
    }

    @Test("TinyASR word joins and pauses yield timestamped lines and plain dictation")
    func testFormatting() throws {
        let data = Data("""
        [
          {"text":"[BLANK_AUDIO]","start":0,"end":0.1},
          {"text":"Hello","start":1.9,"end":2},
          {"text":"!","start":2,"end":2.1,"join":true},
          {"text":"Welcome","start":65.5,"end":66},
          {"text":"back","start":66,"end":66.4},
          {"text":"End","start":6023,"end":6024}
        ]
        """.utf8)
        let words = try JSONDecoder().decode([Word].self, from: data)
        let transcript = SessionTranscriber.format(words)
        #expect(transcript.lines == "[00:01] Hello!\n[01:05] Welcome back\n[100:23] End\n")
        #expect(transcript.plain == "Hello! Welcome back End")
        #expect(SessionTranscriber.format([words[0]]).lines == "No speech detected.\n")
        #expect(SessionTranscriber.format([]).plain.isEmpty)
    }

    @Test("Silent tracks save once without loading models or copying a placeholder")
    func testSilentSession() async throws {
        let session = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: session) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        for track in RecordingTrack.allCases {
            try AVAudioFile(forWriting: track.audioURL(in: session), settings: format.settings).write(from: buffer)
        }
        let transcriber = SessionTranscriber(resources: nil)
        let result = try await transcriber.transcribe(session: session) { _ in }
        #expect(result.savedCount == 2)
        #expect(result.microphoneText == "")
        for track in RecordingTrack.allCases {
            let text = try String(contentsOf: track.transcriptURL(in: session), encoding: .utf8)
            #expect(text == "No speech detected.\n")
        }
        let repeated = try await transcriber.transcribe(session: session) { _ in }
        #expect(repeated.savedCount == 0)
    }

    @Test("Bundled TinyASR transcribes a spoken CAF", .enabled(if: ProcessInfo.processInfo.environment["TINYASR_FIXTURE"] != nil))
    func testBundledTranscription() async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment["TINYASR_FIXTURE"])
        let session = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: session) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: RecordingTrack.microphone.audioURL(in: session))
        let resources = URL(fileURLWithPath: "build/Audio Capture.app/Contents/Resources/TinyASR")
        let result = try await SessionTranscriber(resources: resources).transcribe(session: session) { _ in }
        #expect(result.errors.isEmpty)
        let speech = try #require(result.microphoneText)
        #expect(speech.lowercased().contains("meeting"))
        let text = try String(contentsOf: RecordingTrack.microphone.transcriptURL(in: session), encoding: .utf8)
        #expect(text.hasPrefix("[00:"))
        #expect(text.contains(speech))
    }

    @Test("Only whole silence markers are dropped")
    func testSilenceMarkers() {
        #expect(SessionTranscriber.isSilenceMarker("[BLANK_AUDIO]"))
        #expect(SessionTranscriber.isSilenceMarker("[ Silence ]"))
        #expect(SessionTranscriber.isSilenceMarker("(silence)"))
        #expect(!SessionTranscriber.isSilenceMarker("The silence was long."))
        #expect(!SessionTranscriber.isSilenceMarker("(laughs)"))
    }
}
