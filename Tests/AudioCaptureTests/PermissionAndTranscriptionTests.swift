import AudioToolbox
import AVFoundation
import Foundation
import Testing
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

    @Test("A chosen language turns detection off")
    func testDecodingLanguage() {
        let automatic = SessionTranscriber.decodingOptions(model: .bundledBase, language: nil)
        #expect(automatic.language == nil)
        #expect(automatic.detectLanguage)

        let german = SessionTranscriber.decodingOptions(model: .bundledBase, language: TranscriptionLanguage(code: "de"))
        #expect(german.language == "de")
        #expect(!german.detectLanguage)

        #expect(SessionTranscriber.decodingOptions(model: .distilLargeV3, language: nil).language == "en")

        let cantonese = TranscriptionLanguage(code: "yue")
        #expect(cantonese != nil)
        #expect(SessionTranscriber.decodingOptions(model: .bundledBase, language: cantonese).language == "zh")
        #expect(SessionTranscriber.decodingOptions(model: .small, language: cantonese).language == "zh")
        #expect(SessionTranscriber.decodingOptions(model: .largeV3Turbo, language: cantonese).language == "yue")
        #expect(TranscriptionLanguage(code: "nope") == nil)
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
