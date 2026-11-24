import Foundation
import Testing
@testable import AudioCapture

@Suite("Search Engine Tests")
struct SearchTests {

    @Test("Test FTS5 keyword search and snippet highlighting")
    func testKeywordSearch() async throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("SearchTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("SearchIndex.sqlite3")
        let searchIndex = TranscriptSearchIndex(databaseURL: dbURL)

        let session1 = tempDir.appendingPathComponent("2026-11-24-10-00-00")
        try FileManager.default.createDirectory(at: session1, withIntermediateDirectories: true)

        let micContent = """
        [00:05.10] Welcome everyone to the quarterly design sync.
        [00:15.50] Today we are discussing audio capture architecture and SQLite FTS5 search.
        [00:45.00] Semantic embeddings with NaturalLanguage will enable hybrid ranking.
        """
        try micContent.write(to: session1.appendingPathComponent("microphone.txt"), atomically: true, encoding: .utf8)

        let notesContent = """
        [00:02.00] Action item: review the PR on GitHub.
        [00:30.00] Key takeaway: SQLite FTS5 snippet and BM25 ranking are extremely fast.
        """
        try notesContent.write(to: session1.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        // Index session
        await searchIndex.indexSession(url: session1)

        // 1. Search for FTS5
        let results = await searchIndex.search(query: "FTS5", mode: .keyword)
        #expect(!results.isEmpty)
        #expect(results.count == 2) // Found in microphone.txt and notes.txt

        let micDoc = results.first(where: { $0.trackType == "microphone" })
        #expect(micDoc != nil)
        #expect(micDoc?.sourceTitle == "Microphone")
        #expect(micDoc?.topSnippet.contains("<mark>") == true)

        let notesDoc = results.first(where: { $0.trackType == "notes" })
        #expect(notesDoc != nil)
        #expect(notesDoc?.sourceTitle == "Notes")

        // 2. Check matched segments and timestamps
        if let seg = micDoc?.matchedSegments.first {
            #expect(seg.timestamp != nil)
            #expect(seg.timestamp! >= 15.0 && seg.timestamp! <= 16.0)
            #expect(seg.timestampLabel?.hasPrefix("00:15") == true)
        }

        // 3. Test Hybrid Search
        let hybridResults = await searchIndex.search(query: "design sync meeting", mode: .hybrid)
        #expect(!hybridResults.isEmpty)

        // 4. Test AttributedString highlight
        let snippet = "Discussion on <mark>quarterly</mark> goals."
        let attr = TranscriptSearchIndex.highlightSnippet(snippet)
        #expect(attr.runs.count >= 2)

        let textHighlight = TranscriptSearchIndex.highlightMatches(in: "Discussing quarterly goals", query: "quarterly")
        #expect(textHighlight.runs.count >= 2)

        // 5. Test Document Removal
        await searchIndex.removeDocument(url: session1.appendingPathComponent("microphone.txt"))
        let afterRemoval = await searchIndex.search(query: "architecture", mode: .keyword)
        #expect(afterRemoval.isEmpty)
    }

    @Test("Test query resilience with punctuation and boolean operators")
    func testQueryResilience() async throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("SearchResilience-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let searchIndex = TranscriptSearchIndex(databaseURL: tempDir.appendingPathComponent("SearchIndex.sqlite3"))

        let session = tempDir.appendingPathComponent("2026-11-24-11-00-00")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)

        let content = """
        [00:01.00] Testing special characters: (parentheses), quotes, dashes-and-slashes/plus+symbols!
        [00:05.00] Second line covers machine learning algorithms and neural networks.
        """
        try content.write(to: session.appendingPathComponent("microphone.txt"), atomically: true, encoding: .utf8)
        await searchIndex.indexSession(url: session)

        // Test special punctuation queries don't crash SQLite
        let q1 = await searchIndex.search(query: "(parentheses) + *", mode: .keyword)
        #expect(!q1.isEmpty)

        let q2 = await searchIndex.search(query: "\"machine learning\"", mode: .keyword)
        #expect(!q2.isEmpty)

        let q3 = await searchIndex.search(query: "algorithms OR networks", mode: .keyword)
        #expect(!q3.isEmpty)

        let q4 = await searchIndex.search(query: "nonexistent OR \"another phantom\"", mode: .keyword)
        #expect(q4.isEmpty)
    }

    @Test("Test document update re-indexing")
    func testDocumentUpdate() async throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("SearchUpdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let searchIndex = TranscriptSearchIndex(databaseURL: tempDir.appendingPathComponent("SearchIndex.sqlite3"))
        let session = tempDir.appendingPathComponent("2026-11-24-11-30-00")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)

        let fileURL = session.appendingPathComponent("system.txt")
        try "Original content before edit".write(to: fileURL, atomically: true, encoding: .utf8)
        await searchIndex.indexDocument(fileURL: fileURL, sessionURL: session, sourceTitle: "System audio", trackType: "system")

        let hit1 = await searchIndex.search(query: "Original", mode: .keyword)
        #expect(!hit1.isEmpty)

        // Now update document content
        await searchIndex.indexDocument(fileURL: fileURL, sessionURL: session, sourceTitle: "System audio", trackType: "system", content: "Brand new updated text after user edit")

        let hitOld = await searchIndex.search(query: "Original", mode: .keyword)
        #expect(hitOld.isEmpty)

        let hitNew = await searchIndex.search(query: "updated", mode: .keyword)
        #expect(!hitNew.isEmpty)
        #expect(hitNew.first?.topSnippet.contains("<mark>updated</mark>") == true)
    }

    @Test("Test TranscriptLibrary integration")
    func testTranscriptLibraryIntegration() async throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LibTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recordings = tempDir.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)

        let session = recordings.appendingPathComponent("2026-11-24-12-00-00")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)

        let sysContent = "[00:10.00] Testing system audio playback."
        try sysContent.write(to: session.appendingPathComponent("system.txt"), atomically: true, encoding: .utf8)

        let notesContent = "Important meeting note without timestamps."
        try notesContent.write(to: session.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let library = await MainActor.run {
            TranscriptLibrary(recordings: recordings)
        }

        // Wait a moment for background indexing
        try await Task.sleep(nanoseconds: 300_000_000)

        let searchHits = await library.search(query: "playback", mode: .keyword)
        #expect(!searchHits.isEmpty)
        #expect(searchHits.first?.sourceTitle == "System audio")

        let noteHits = await library.search(query: "meeting note", mode: .keyword)
        #expect(!noteHits.isEmpty)
        #expect(noteHits.first?.sourceTitle == "Notes")
    }
}
