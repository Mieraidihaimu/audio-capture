import Foundation
import Testing
@testable import AudioCapture

@Suite("Export Tests")
struct ExportTests {

    @Test("SRT formatting produces valid numbered cues with comma milliseconds")
    @MainActor
    func testSRTFormatting() {
        let raw = """
        [00:00:05] Hello everyone.
        [00:00:12] Welcome to the demo.
        """
        let srt = TranscriptLibrary.srtContent(from: raw)
        let expected = """
        1
        00:00:05,000 --> 00:00:12,000
        Hello everyone.

        2
        00:00:12,000 --> 00:00:17,000
        Welcome to the demo.
        """ + "\n"
        #expect(srt == expected)
    }

    @Test("WebVTT formatting produces WEBVTT header and dot milliseconds")
    @MainActor
    func testVTTFormatting() {
        let raw = "[00:01:02] Testing WebVTT output.\n"
        let vtt = TranscriptLibrary.vttContent(from: raw)
        let expected = """
        WEBVTT

        00:01:02.000 --> 00:01:07.000
        Testing WebVTT output.
        """ + "\n"
        #expect(vtt == expected)
    }

    @Test("Merged timeline interleaves system and microphone cues chronologically")
    @MainActor
    func testMergedTimeline() {
        let sys = """
        [00:00:02] System audio starts here.
        [00:00:15] Remote speaker replies.
        """
        let mic = """
        [00:00:08] Local microphone question.
        """
        let merged = TranscriptLibrary.mergedTimeline(systemRaw: sys, microphoneRaw: mic)
        let expected = """
        [00:00:02] **System:** System audio starts here.
        [00:00:08] **You:** Local microphone question.
        [00:00:15] **System:** Remote speaker replies.
        """
        #expect(merged == expected)
    }

    @Test("Empty or no-speech transcripts produce empty SRT and minimal VTT")
    @MainActor
    func testEmptySubtitles() {
        #expect(TranscriptLibrary.srtContent(from: "No speech detected.\n") == "")
        #expect(TranscriptLibrary.vttContent(from: "No speech detected.\n") == "WEBVTT\n")
    }

    @Test("Minute timestamps and legacy hour timestamps share one timeline")
    @MainActor
    func testMinuteTimestamps() {
        let raw = "[01:23]\nStart\n[01:02:03] Middle\n[123:45] No speech detected.\n"
        let cues = TranscriptLibrary.parseCues(from: raw)
        #expect(cues.map(\.startSeconds) == [83, 3723, 7425])
        #expect(cues.map(\.text) == ["Start", "Middle", "No speech detected."])
    }
}
