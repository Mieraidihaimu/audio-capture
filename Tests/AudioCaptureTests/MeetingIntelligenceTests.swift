import Foundation
import Testing
@testable import AudioCapture

private actor MockGeneratorState {
    var singlePassCalls = 0
    var mapCalls: [String] = []
    var reduceCalls = 0
    var lastScratchpadContext: String?
    var failChunkSubstring: String?
    var failChunkError: MeetingIntelligenceError?
    var failOnceSubstring: String?
    var availabilityState: BriefModelAvailability = .available

    func setAvailability(_ value: BriefModelAvailability) {
        availabilityState = value
    }

    func setFailChunk(substring: String?, error: MeetingIntelligenceError?) {
        failChunkSubstring = substring
        failChunkError = error
    }

    func setFailOnce(substring: String?) {
        failOnceSubstring = substring
    }

    func recordSinglePass(scratchpad: String?) {
        singlePassCalls += 1
        lastScratchpadContext = scratchpad
    }

    func recordMap(chunk: String) throws {
        mapCalls.append(chunk)
        if let failOnce = failOnceSubstring, chunk.contains(failOnce) {
            failOnceSubstring = nil
            throw MeetingIntelligenceError.contextWindowExceeded
        }
        if let sub = failChunkSubstring, chunk.contains(sub), let err = failChunkError {
            throw err
        }
    }

    func recordReduce(scratchpad: String?) {
        reduceCalls += 1
        lastScratchpadContext = scratchpad
    }
}

private struct MockBriefGenerator: BriefGenerating {
    let state: MockGeneratorState
    let fixedAvailability: BriefModelAvailability

    init(state: MockGeneratorState, availability: BriefModelAvailability = .available) {
        self.state = state
        self.fixedAvailability = availability
    }

    func availability() -> BriefModelAvailability {
        fixedAvailability
    }

    func generateSinglePass(
        transcript: String,
        scratchpadContext: String?,
        template: BriefTemplate,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload {
        await state.recordSinglePass(scratchpad: scratchpadContext)
        await onPartial(PartialMeetingBrief(summary: "Streaming summary…"))
        return MeetingBriefPayload(
            summary: "Single-pass summary for \(template.rawValue).",
            decisions: [BriefDecision(text: "Ship on Friday", rationale: "Tests green", timestampSeconds: 42)],
            actionItems: [BriefActionItem(task: "Publish release notes", owner: "You", timestampSeconds: 95)],
            openQuestions: ["Do we need Intel notarization?"],
            scratchpadHighlights: scratchpadContext == nil ? [] : ["Fused live scratchpad note"]
        )
    }

    func extractChunkDigest(
        chunkText: String,
        template: BriefTemplate
    ) async throws -> ChunkDigestPayload {
        try await state.recordMap(chunk: chunkText)
        return ChunkDigestPayload(
            keyPoints: ["Point from chunk (\(chunkText.prefix(18)))"],
            decisions: [BriefDecision(text: "Decision from chunk", timestampSeconds: 120)],
            actionItems: [BriefActionItem(task: "Follow up on chunk task", owner: "Maya", timestampSeconds: 185)],
            openQuestions: ["Any edge cases left?"]
        )
    }

    func reduceDigests(
        digests: [ChunkDigestPayload],
        scratchpadContext: String?,
        template: BriefTemplate,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload {
        await state.recordReduce(scratchpad: scratchpadContext)
        await onPartial(PartialMeetingBrief(summary: "Synthesizing \(digests.count) digests…"))
        return MeetingBriefPayload(
            summary: "Synthesized \(digests.count) chunks using \(template.rawValue).",
            decisions: digests.flatMap(\.decisions),
            actionItems: digests.flatMap(\.actionItems),
            openQuestions: digests.flatMap(\.openQuestions),
            scratchpadHighlights: scratchpadContext == nil ? [] : ["Expanded scratchpad note"]
        )
    }
}

@Suite("Meeting Intelligence Tests")
struct MeetingIntelligenceTests {

    @Test("TranscriptChunker preserves line boundaries and handles oversized lines")
    func testTranscriptChunking() {
        let lines = (1...20).map { i in
            "[00:\(String(format: "%02d", i)):00] Speaker discussed item number \(i) in moderate detail."
        }
        let transcript = lines.joined(separator: "\n")

        let chunks = TranscriptChunker.chunk(transcript: transcript, maxChunkChars: 450)
        #expect(chunks.count >= 3)
        for chunk in chunks {
            #expect(chunk.count <= 450)
            #expect(chunk.contains("[00:"))
        }
        let reconstructed = chunks.joined(separator: "\n")
        #expect(reconstructed == transcript)

        // Oversized single line splits safely on word boundaries
        let hugeLine = Array(repeating: "architecture", count: 120).joined(separator: " ")
        let splitHuge = TranscriptChunker.chunk(transcript: hugeLine, maxChunkChars: 400)
        #expect(splitHuge.count >= 3)
        for part in splitHuge {
            #expect(part.count <= 400)
        }
    }

    @Test("TranscriptHash detects edits to either transcript or scratchpad")
    func testHashStalenessDetection() {
        let h1 = MeetingBriefFormatter.transcriptHash(transcript: "[00:00:05] Hello team", scratchpadText: "Check API")
        let h2 = MeetingBriefFormatter.transcriptHash(transcript: "[00:00:05] Hello team", scratchpadText: "Check API")
        let h3 = MeetingBriefFormatter.transcriptHash(transcript: "[00:00:05] Hello everyone", scratchpadText: "Check API")
        let h4 = MeetingBriefFormatter.transcriptHash(transcript: "[00:00:05] Hello team", scratchpadText: "Check API v2")

        #expect(h1 == h2)
        #expect(h1 != h3)
        #expect(h1 != h4)
    }

    @Test("Markdown formatter produces Obsidian/Notion-ready sections with timestamps")
    func testMarkdownExport() {
        let brief = MeetingBrief(
            template: .engineeringStandup,
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            transcriptHash: "abc123",
            summary: "Team aligned on shipping local meeting intelligence.",
            decisions: [BriefDecision(text: "Use FoundationModels", rationale: "Zero cloud", timestampSeconds: 125)],
            actionItems: [BriefActionItem(task: "Add unit tests", owner: "You", timestampSeconds: 305)],
            openQuestions: ["Should auto-brief run at utility QoS?"],
            scratchpadHighlights: ["Highlighted latency budget"]
        )

        let md = MeetingBriefFormatter.markdown(
            for: brief,
            title: "System audio",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            sessionName: "2026-11-29_12-00-00"
        )

        #expect(md.contains("# Meeting Brief: System audio"))
        #expect(md.contains("## Executive Summary"))
        #expect(md.contains("Use FoundationModels"))
        #expect(md.contains("`[02:05]`"))
        #expect(md.contains("- [ ] **You:** Add unit tests `[05:05]`"))
        #expect(md.contains("## Scratchpad Highlights"))
    }

    @Test("Single-pass brief streams partials and fuses scratchpad context")
    func testSinglePassGeneration() async throws {
        let state = MockGeneratorState()
        let service = MeetingIntelligenceService(
            generator: MockBriefGenerator(state: state),
            maxChunkChars: 5_000
        )
        let session = URL(fileURLWithPath: "/tmp/session-\(UUID().uuidString)")
        let transcript = Array(repeating: "[00:00:10] Discussing Q4 roadmap and Core ML performance.", count: 10)
            .joined(separator: "\n")

        final class Collector: @unchecked Sendable {
            var updates: [BriefProgressUpdate] = []
        }
        let collector = Collector()

        let brief = try await service.generateBrief(
            session: session,
            transcript: transcript,
            scratchpadContext: "[00:10] Ask about latency",
            template: .scratchpadExpansion,
            allowShortTranscript: false
        ) { update in
            collector.updates.append(update)
        }

        #expect(await state.singlePassCalls == 1)
        #expect(await state.reduceCalls == 0)
        #expect(await state.lastScratchpadContext == "[00:10] Ask about latency")
        #expect(brief.template == .scratchpadExpansion)
        #expect(brief.scratchpadHighlights == ["Fused live scratchpad note"])
        #expect(collector.updates.contains { $0.partial?.summary == "Streaming summary…" })
    }

    @Test("Map-Reduce runs across multi-chunk transcript and recovers from context overflow")
    func testMapReduceAndOverflowRecovery() async throws {
        let state = MockGeneratorState()
        await state.setFailOnce(substring: "SEGMENT_TWO_MARKER")
        let service = MeetingIntelligenceService(
            generator: MockBriefGenerator(state: state),
            maxChunkChars: 420
        )
        let session = URL(fileURLWithPath: "/tmp/session-mr-\(UUID().uuidString)")

        let part1 = (1...8).map { "[00:01:\(String(format: "%02d", $0))] Opening remarks on architecture and testing." }
        let part2 = (1...8).map { "[00:05:\(String(format: "%02d", $0))] SEGMENT_TWO_MARKER deep dive into storage and search." }
        let transcript = (part1 + part2).joined(separator: "\n")

        let brief = try await service.generateBrief(
            session: session,
            transcript: transcript,
            scratchpadContext: "Pin decision on SQLite",
            template: .executiveBrief
        )

        #expect(await state.reduceCalls == 1)
        #expect(await state.mapCalls.count >= 3)
        #expect(await state.lastScratchpadContext == "Pin decision on SQLite")
        #expect(!brief.decisions.isEmpty)
        #expect(!brief.actionItems.isEmpty)
    }

    @Test("Guardrail violation on one chunk skips gracefully with warning")
    func testGuardrailPartialSkip() async throws {
        let state = MockGeneratorState()
        await state.setFailChunk(
            substring: "SENSITIVE_SEGMENT",
            error: .guardrailBlocked("Policy test")
        )
        let service = MeetingIntelligenceService(
            generator: MockBriefGenerator(state: state),
            maxChunkChars: 420
        )
        let session = URL(fileURLWithPath: "/tmp/session-guard-\(UUID().uuidString)")

        let part1 = (1...8).map { "[00:01:\(String(format: "%02d", $0))] Normal engineering update about SwiftUI layout." }
        let part2 = (1...8).map { "[00:05:\(String(format: "%02d", $0))] SENSITIVE_SEGMENT discussion blocked by guardrails." }
        let transcript = (part1 + part2).joined(separator: "\n")

        let brief = try await service.generateBrief(
            session: session,
            transcript: transcript,
            scratchpadContext: nil,
            template: .executiveBrief
        )

        #expect(!brief.warnings.isEmpty)
        #expect(brief.warnings.first?.contains("guardrails") == true)
        #expect(!brief.summary.isEmpty)
    }

    @Test("Short transcript and unavailable model fail cleanly with clear errors")
    func testShortTranscriptAndUnavailableGating() async {
        let state = MockGeneratorState()
        let service = MeetingIntelligenceService(generator: MockBriefGenerator(state: state))
        let session = URL(fileURLWithPath: "/tmp/session-short-\(UUID().uuidString)")

        do {
            _ = try await service.generateBrief(
                session: session,
                transcript: "[00:00:01] Testing one two.",
                scratchpadContext: nil,
                template: .executiveBrief,
                allowShortTranscript: false
            )
            Issue.record("Expected transcriptTooShort error")
        } catch let err as MeetingIntelligenceError {
            if case .transcriptTooShort = err {
                // expected
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        let unavailableService = MeetingIntelligenceService(
            generator: MockBriefGenerator(
                state: state,
                availability: .unavailable(reason: "Apple Intelligence disabled", canOpenSettings: true)
            )
        )
        do {
            _ = try await unavailableService.generateBrief(
                session: session,
                transcript: "Long enough transcript content for testing.",
                scratchpadContext: nil,
                template: .executiveBrief
            )
            Issue.record("Expected modelUnavailable error")
        } catch let err as MeetingIntelligenceError {
            #expect(err == .modelUnavailable("Apple Intelligence disabled"))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("TranscriptLibrary and SearchIndex persist and index MeetingBriefs")
    @MainActor
    func testBriefPersistenceAndSearchIndexing() async throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("BriefLib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recordings = tempDir.appendingPathComponent("Recordings", isDirectory: true)
        let session = recordings.appendingPathComponent("2026-11-29_14-00-00", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)

        try "[00:00:05] Welcome to the sync.\n".write(
            to: session.appendingPathComponent("system.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "[00:00:10] Let's adopt on-device FoundationModels.\n".write(
            to: session.appendingPathComponent("microphone.txt"),
            atomically: true,
            encoding: .utf8
        )

        let scratchpad = ScratchpadDocument(
            entries: [ScratchpadEntry(timestamp: 10, text: "Check latency target")]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(scratchpad).write(to: session.appendingPathComponent("scratchpad.json"))

        let suiteName = "AudioCapture.TestBrief.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dbURL = tempDir.appendingPathComponent("SearchIndex.sqlite3")
        let searchIndex = TranscriptSearchIndex(databaseURL: dbURL)
        let library = TranscriptLibrary(recordings: recordings, defaults: defaults, searchIndex: searchIndex)

        let inputs = library.briefInputs(for: session)
        #expect(inputs.transcript.contains("**System:**"))
        #expect(inputs.transcript.contains("**You:**"))
        #expect(inputs.scratchpadContext?.contains("Check latency target") == true)

        let brief = MeetingBrief(
            template: .executiveBrief,
            transcriptHash: inputs.hash,
            summary: "Aligned on deploying quantum-safe local encryption.",
            decisions: [BriefDecision(text: "Adopt local encryption", timestampSeconds: 10)],
            actionItems: [BriefActionItem(task: "Audit keychain storage", owner: "You", timestampSeconds: 15)],
            openQuestions: []
        )
        try library.saveBrief(brief, for: session)

        // Allow async indexing task to commit
        try await Task.sleep(for: .milliseconds(250))

        let loadedFileBrief = library.brief(for: session)
        #expect(loadedFileBrief?.summary == brief.summary)

        let loadedDBBrief = await searchIndex.loadSessionBrief(sessionURL: session)
        #expect(loadedDBBrief?.transcriptHash == inputs.hash)

        let searchHits = await library.search(query: "encryption", mode: .keyword)
        #expect(searchHits.contains {
            $0.trackType == "brief"
                && $0.sessionURL.resolvingSymlinksInPath().standardizedFileURL == session.resolvingSymlinksInPath().standardizedFileURL
        })
    }
}
