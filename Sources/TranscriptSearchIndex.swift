import Foundation
import NaturalLanguage
import SQLite3
import SwiftUI
import os

private let log = Logger(subsystem: "AudioCapture", category: "TranscriptSearchIndex")

// MARK: - Search Mode

public enum SearchMode: String, CaseIterable, Identifiable, Sendable {
    case hybrid = "Hybrid"
    case keyword = "Keyword"
    case semantic = "Semantic"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .hybrid: "Hybrid (BM25 + AI)"
        case .keyword: "Keyword (FTS5)"
        case .semantic: "Semantic (AI)"
        }
    }

    public var icon: String {
        switch self {
        case .hybrid: "sparkles"
        case .keyword: "text.magnifyingglass"
        case .semantic: "brain"
        }
    }
}

// MARK: - Search Result Models

public struct SearchResultSegment: Identifiable, Sendable, Hashable {
    public let id: String
    public let segmentIndex: Int
    public let timestamp: TimeInterval?
    public let timestampLabel: String?
    public let text: String
    public let snippet: String
    public let score: Double

    public init(
        id: String = UUID().uuidString,
        segmentIndex: Int,
        timestamp: TimeInterval?,
        timestampLabel: String?,
        text: String,
        snippet: String,
        score: Double
    ) {
        self.id = id
        self.segmentIndex = segmentIndex
        self.timestamp = timestamp
        self.timestampLabel = timestampLabel
        self.text = text
        self.snippet = snippet
        self.score = score
    }

    public var attributedSnippet: AttributedString {
        TranscriptSearchIndex.highlightSnippet(snippet)
    }
}

public struct SearchResultDocument: Identifiable, Sendable, Hashable {
    public let id: String // File URL path
    public let url: URL
    public let sessionURL: URL
    public let sessionName: String
    public let trackType: String
    public let sourceTitle: String
    public let date: Date
    public let totalMatchCount: Int
    public let topScore: Double
    public let topSnippet: String
    public let matchedSegments: [SearchResultSegment]

    public init(
        id: String,
        url: URL,
        sessionURL: URL,
        sessionName: String,
        trackType: String,
        sourceTitle: String,
        date: Date,
        totalMatchCount: Int,
        topScore: Double,
        topSnippet: String,
        matchedSegments: [SearchResultSegment]
    ) {
        self.id = id
        self.url = url
        self.sessionURL = sessionURL
        self.sessionName = sessionName
        self.trackType = trackType
        self.sourceTitle = sourceTitle
        self.date = date
        self.totalMatchCount = totalMatchCount
        self.topScore = topScore
        self.topSnippet = topSnippet
        self.matchedSegments = matchedSegments
    }

    public var attributedSnippet: AttributedString {
        TranscriptSearchIndex.highlightSnippet(topSnippet)
    }
}

// MARK: - Local Search Index Engine (SQLite3 FTS5 + NLEmbedding)

public actor TranscriptSearchIndex {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var db: OpaquePointer?
    public let databaseURL: URL
    private let sentenceEmbedding: NLEmbedding?

    public init(databaseURL: URL? = nil) {
        let url: URL
        if let databaseURL {
            url = databaseURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            let folder = appSupport.appendingPathComponent("Audio Capture", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            url = folder.appendingPathComponent("SearchIndex.sqlite3")
        }
        self.databaseURL = url
        self.sentenceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)
        self.db = Self.openAndConfigure(url: url)
    }

    isolated deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func openAndConfigure(url: URL) -> OpaquePointer? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(url.path, &pointer, flags, nil) != SQLITE_OK {
            let err = pointer != nil ? String(cString: sqlite3_errmsg(pointer)) : "unknown error"
            log.error("Failed to open SQLite database at \(url.path): \(err)")
            return pointer
        }

        // Enable WAL mode & foreign keys
        sqlite3_exec(pointer, "PRAGMA journal_mode = WAL;", nil, nil, nil)
        sqlite3_exec(pointer, "PRAGMA synchronous = NORMAL;", nil, nil, nil)
        sqlite3_exec(pointer, "PRAGMA foreign_keys = ON;", nil, nil, nil)

        // Create schemas
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS documents (
            document_id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            session_name TEXT NOT NULL,
            track_type TEXT NOT NULL,
            source_title TEXT NOT NULL,
            file_path TEXT UNIQUE NOT NULL,
            last_modified REAL NOT NULL,
            segment_count INTEGER NOT NULL DEFAULT 0,
            full_text TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS segments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            document_id TEXT NOT NULL,
            segment_index INTEGER NOT NULL,
            timestamp_seconds REAL,
            timestamp_label TEXT,
            text TEXT NOT NULL,
            FOREIGN KEY(document_id) REFERENCES documents(document_id) ON DELETE CASCADE
        );

        CREATE INDEX IF NOT EXISTS idx_segments_doc ON segments(document_id);

        CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(
            document_id UNINDEXED,
            segment_index UNINDEXED,
            timestamp_seconds UNINDEXED,
            timestamp_label UNINDEXED,
            session_name,
            source_title,
            text,
            tokenize = "porter unicode61 remove_diacritics 2"
        );

        CREATE TABLE IF NOT EXISTS session_briefs (
            session_id TEXT PRIMARY KEY,
            brief_json TEXT NOT NULL,
            brief_template TEXT NOT NULL,
            brief_transcript_hash TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        if sqlite3_exec(pointer, schemaSQL, nil, nil, nil) != SQLITE_OK {
            let err = pointer != nil ? String(cString: sqlite3_errmsg(pointer)) : "unknown error"
            log.error("Failed to initialize database tables: \(err)")
        } else {
            log.info("Search database initialized successfully at \(url.path)")
        }
        return pointer
    }

    // MARK: - Indexing

    public func indexLibrary(recordingsFolder: URL, importedSessions: [URL] = []) {
        var sessions: [URL] = []
        if FileManager.default.fileExists(atPath: recordingsFolder.path) {
            if let list = try? FileManager.default.contentsOfDirectory(
                at: recordingsFolder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
            ) {
                sessions.append(contentsOf: list.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true })
            }
        }
        sessions.append(contentsOf: importedSessions)

        var indexedDocIDs: Set<String> = []

        for session in Set(sessions.map { $0.standardizedFileURL }) {
            let docs = indexSessionDirectory(session)
            indexedDocIDs.formUnion(docs)
        }

        // Cleanup files that no longer exist
        cleanupOrphanedDocuments(validIDs: indexedDocIDs)
    }

    public func indexSession(url: URL) {
        let standardized = url.standardizedFileURL
        _ = indexSessionDirectory(standardized)
    }

    @discardableResult
    private func indexSessionDirectory(_ session: URL) -> [String] {
        var indexedDocIDs: [String] = []

        // Audio track transcripts: system.txt, microphone.txt
        let tracks: [(track: String, title: String, filename: String)] = [
            ("system", "System audio", "system.txt"),
            ("microphone", "Microphone", "microphone.txt"),
            ("notes", "Notes", "notes.txt")
        ]

        for item in tracks {
            let fileURL = session.appendingPathComponent(item.filename)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                indexDocumentFile(fileURL: fileURL, sessionURL: session, sourceTitle: item.title, trackType: item.track)
                indexedDocIDs.append(fileURL.path)
            }
        }

        // Also check any extra .txt files in session that might be custom notes/scratchpads
        if let files = try? FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) {
            for file in files where file.pathExtension == "txt" {
                let name = file.lastPathComponent
                if name != "system.txt" && name != "microphone.txt" && name != "notes.txt" {
                    let title = file.deletingPathExtension().lastPathComponent.capitalized
                    indexDocumentFile(fileURL: file, sessionURL: session, sourceTitle: title, trackType: "notes")
                    indexedDocIDs.append(file.path)
                }
            }
        }

        // Index Meeting Brief if brief.json exists in session
        let briefURL = session.appendingPathComponent("brief.json")
        if FileManager.default.fileExists(atPath: briefURL.path),
           let data = try? Data(contentsOf: briefURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let brief = try? decoder.decode(MeetingBrief.self, from: data) {
                persistSessionBrief(brief, sessionURL: session, briefData: data)
                let searchable = MeetingBriefFormatter.searchableText(for: brief)
                if !searchable.isEmpty {
                    indexDocumentFile(
                        fileURL: briefURL,
                        sessionURL: session,
                        sourceTitle: "Meeting Brief",
                        trackType: "brief",
                        explicitContent: searchable
                    )
                    indexedDocIDs.append(briefURL.path)
                }
            }
        }

        return indexedDocIDs
    }

    public func indexBrief(_ brief: MeetingBrief, sessionURL: URL) {
        let standardized = sessionURL.standardizedFileURL
        let briefURL = standardized.appendingPathComponent("brief.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(brief) {
            persistSessionBrief(brief, sessionURL: standardized, briefData: data)
        }
        let searchable = MeetingBriefFormatter.searchableText(for: brief)
        if !searchable.isEmpty {
            indexDocumentFile(
                fileURL: briefURL,
                sessionURL: standardized,
                sourceTitle: "Meeting Brief",
                trackType: "brief",
                explicitContent: searchable
            )
        }
    }

    public func loadSessionBrief(sessionURL: URL) -> MeetingBrief? {
        guard let db else { return nil }
        let sql = "SELECT brief_json FROM session_briefs WHERE session_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionURL.standardizedFileURL.path, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cString = sqlite3_column_text(stmt, 0) else { return nil }
        let json = String(cString: cString)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MeetingBrief.self, from: Data(json.utf8))
    }

    private func persistSessionBrief(_ brief: MeetingBrief, sessionURL: URL, briefData: Data) {
        guard let db, let json = String(data: briefData, encoding: .utf8) else { return }
        let sql = """
        INSERT INTO session_briefs (session_id, brief_json, brief_template, brief_transcript_hash, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(session_id) DO UPDATE SET
            brief_json = excluded.brief_json,
            brief_template = excluded.brief_template,
            brief_transcript_hash = excluded.brief_transcript_hash,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionURL.standardizedFileURL.path, -1, Self.transient)
        sqlite3_bind_text(stmt, 2, json, -1, Self.transient)
        sqlite3_bind_text(stmt, 3, brief.template.rawValue, -1, Self.transient)
        sqlite3_bind_text(stmt, 4, brief.transcriptHash, -1, Self.transient)
        sqlite3_bind_double(stmt, 5, brief.generatedAt.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    public func indexDocument(fileURL: URL, sessionURL: URL, sourceTitle: String, trackType: String, content: String? = nil) {
        indexDocumentFile(fileURL: fileURL, sessionURL: sessionURL, sourceTitle: sourceTitle, trackType: trackType, explicitContent: content)
    }

    private func indexDocumentFile(fileURL: URL, sessionURL: URL, sourceTitle: String, trackType: String, explicitContent: String? = nil) {
        guard let db else { return }

        let docID = fileURL.path
        let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        let modTime = modDate.timeIntervalSince1970

        // Check if existing document has same or newer modified date
        if explicitContent == nil {
            var checkStmt: OpaquePointer?
            let checkSql = "SELECT last_modified FROM documents WHERE document_id = ?;"
            if sqlite3_prepare_v2(db, checkSql, -1, &checkStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(checkStmt, 1, docID, -1, Self.transient)
                if sqlite3_step(checkStmt) == SQLITE_ROW {
                    let existingMod = sqlite3_column_double(checkStmt, 0)
                    if existingMod >= modTime {
                        // Already up to date
                        sqlite3_finalize(checkStmt)
                        return
                    }
                }
                sqlite3_finalize(checkStmt)
            }
        }

        let fullText: String
        if let explicitContent {
            fullText = explicitContent
        } else if let content = try? String(contentsOf: fileURL, encoding: .utf8) {
            fullText = content
        } else {
            return
        }

        let segments = TranscriptParser.parse(text: fullText)
        let sessionName = sessionURL.lastPathComponent

        sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)

        // Remove old document data
        deleteDocumentData(docID: docID)

        // Insert document
        var docStmt: OpaquePointer?
        let docSql = """
        INSERT INTO documents (
            document_id, session_id, session_name, track_type, source_title, file_path, last_modified, segment_count, full_text
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        if sqlite3_prepare_v2(db, docSql, -1, &docStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(docStmt, 1, docID, -1, Self.transient)
            sqlite3_bind_text(docStmt, 2, sessionURL.path, -1, Self.transient)
            sqlite3_bind_text(docStmt, 3, sessionName, -1, Self.transient)
            sqlite3_bind_text(docStmt, 4, trackType, -1, Self.transient)
            sqlite3_bind_text(docStmt, 5, sourceTitle, -1, Self.transient)
            sqlite3_bind_text(docStmt, 6, docID, -1, Self.transient)
            sqlite3_bind_double(docStmt, 7, modTime)
            sqlite3_bind_int(docStmt, 8, Int32(segments.count))
            sqlite3_bind_text(docStmt, 9, fullText, -1, Self.transient)
            sqlite3_step(docStmt)
            sqlite3_finalize(docStmt)
        }

        // Insert segments into segments table and search_fts virtual table
        var segStmt: OpaquePointer?
        let segSql = "INSERT INTO segments (document_id, segment_index, timestamp_seconds, timestamp_label, text) VALUES (?, ?, ?, ?, ?);"
        sqlite3_prepare_v2(db, segSql, -1, &segStmt, nil)

        var ftsStmt: OpaquePointer?
        let ftsSql = "INSERT INTO search_fts (document_id, segment_index, timestamp_seconds, timestamp_label, session_name, source_title, text) VALUES (?, ?, ?, ?, ?, ?, ?);"
        sqlite3_prepare_v2(db, ftsSql, -1, &ftsStmt, nil)

        for (index, seg) in segments.enumerated() {
            // Insert into segments
            if let segStmt {
                sqlite3_reset(segStmt)
                sqlite3_bind_text(segStmt, 1, docID, -1, Self.transient)
                sqlite3_bind_int(segStmt, 2, Int32(index))
                if let t = seg.time {
                    sqlite3_bind_double(segStmt, 3, t)
                } else {
                    sqlite3_bind_null(segStmt, 3)
                }
                if let lbl = seg.timestampLabel {
                    sqlite3_bind_text(segStmt, 4, lbl, -1, Self.transient)
                } else {
                    sqlite3_bind_null(segStmt, 4)
                }
                sqlite3_bind_text(segStmt, 5, seg.text, -1, Self.transient)
                sqlite3_step(segStmt)
            }

            // Insert into search_fts
            if let ftsStmt {
                sqlite3_reset(ftsStmt)
                sqlite3_bind_text(ftsStmt, 1, docID, -1, Self.transient)
                sqlite3_bind_int(ftsStmt, 2, Int32(index))
                if let t = seg.time {
                    sqlite3_bind_double(ftsStmt, 3, t)
                } else {
                    sqlite3_bind_null(ftsStmt, 3)
                }
                if let lbl = seg.timestampLabel {
                    sqlite3_bind_text(ftsStmt, 4, lbl, -1, Self.transient)
                } else {
                    sqlite3_bind_null(ftsStmt, 4)
                }
                sqlite3_bind_text(ftsStmt, 5, sessionName, -1, Self.transient)
                sqlite3_bind_text(ftsStmt, 6, sourceTitle, -1, Self.transient)
                sqlite3_bind_text(ftsStmt, 7, seg.text, -1, Self.transient)
                sqlite3_step(ftsStmt)
            }
        }

        sqlite3_finalize(segStmt)
        sqlite3_finalize(ftsStmt)

        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        log.debug("Indexed transcript '\(sourceTitle)' in \(sessionName) (\(segments.count) segments)")
    }

    public func removeDocument(url: URL) {
        guard let db else { return }
        sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)
        deleteDocumentData(docID: url.path)
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        log.info("Removed document \(url.path) from index")
    }

    private func deleteDocumentData(docID: String) {
        guard let db else { return }
        var delDoc: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM documents WHERE document_id = ?;", -1, &delDoc, nil) == SQLITE_OK {
            sqlite3_bind_text(delDoc, 1, docID, -1, Self.transient)
            sqlite3_step(delDoc)
            sqlite3_finalize(delDoc)
        }

        var delSeg: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM segments WHERE document_id = ?;", -1, &delSeg, nil) == SQLITE_OK {
            sqlite3_bind_text(delSeg, 1, docID, -1, Self.transient)
            sqlite3_step(delSeg)
            sqlite3_finalize(delSeg)
        }

        var delFTS: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM search_fts WHERE document_id = ?;", -1, &delFTS, nil) == SQLITE_OK {
            sqlite3_bind_text(delFTS, 1, docID, -1, Self.transient)
            sqlite3_step(delFTS)
            sqlite3_finalize(delFTS)
        }
    }

    private func cleanupOrphanedDocuments(validIDs: Set<String>) {
        guard let db else { return }
        var stmt: OpaquePointer?
        var toRemove: [String] = []
        if sqlite3_prepare_v2(db, "SELECT document_id, file_path FROM documents;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let docID = String(cString: sqlite3_column_text(stmt, 0))
                let path = String(cString: sqlite3_column_text(stmt, 1))
                if !validIDs.contains(docID) && !FileManager.default.fileExists(atPath: path) {
                    toRemove.append(docID)
                }
            }
            sqlite3_finalize(stmt)
        }

        if !toRemove.isEmpty {
            sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)
            for docID in toRemove {
                deleteDocumentData(docID: docID)
            }
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
            log.info("Cleaned up \(toRemove.count) orphaned document(s) from index")
        }
    }

    // MARK: - Search Engine Execution

    public func search(query: String, mode: SearchMode = .hybrid, limit: Int = 100) -> [SearchResultDocument] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        switch mode {
        case .keyword:
            return executeKeywordSearch(query: trimmed, limit: limit)
        case .hybrid:
            let keywordResults = executeKeywordSearch(query: trimmed, limit: limit * 2)
            if !keywordResults.isEmpty {
                return rerankHybrid(results: keywordResults, query: trimmed, limit: limit)
            } else {
                // If keyword search has 0 matches (e.g. paraphrase or concept), fall back to semantic search
                return executeSemanticSearch(query: trimmed, limit: limit)
            }
        case .semantic:
            return executeSemanticSearch(query: trimmed, limit: limit)
        }
    }

    private struct MatchRow: Sendable {
        let docID: String
        let segIndex: Int
        let time: TimeInterval?
        let label: String?
        let snippet: String
        let bm25: Double
        let text: String
    }

    // MARK: - FTS5 Keyword Search (BM25 + Snippet)

    private func executeKeywordSearch(query: String, limit: Int) -> [SearchResultDocument] {
        guard let db else { return [] }

        let ftsQuery = buildFTS5Query(from: query)
        guard !ftsQuery.isEmpty else { return [] }

        // Fetch matched segments with BM25 rank and snippet
        let sql = """
        SELECT
            document_id,
            segment_index,
            timestamp_seconds,
            timestamp_label,
            snippet(search_fts, -1, "<mark>", "</mark>", "…", 15),
            bm25(search_fts, 1.0, 1.0, 5.0),
            text
        FROM search_fts
        WHERE search_fts MATCH ?
        ORDER BY bm25(search_fts, 1.0, 1.0, 5.0)
        LIMIT ?;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log.error("Failed to prepare FTS5 query: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }

        sqlite3_bind_text(stmt, 1, ftsQuery, -1, Self.transient)
        sqlite3_bind_int(stmt, 2, Int32(limit * 3))

        var matches: [MatchRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let docID = String(cString: sqlite3_column_text(stmt, 0))
            let segIndex = Int(sqlite3_column_int(stmt, 1))
            let time: TimeInterval? = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? sqlite3_column_double(stmt, 2) : nil
            let label: String? = sqlite3_column_type(stmt, 3) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 3)) : nil
            let snippet = String(cString: sqlite3_column_text(stmt, 4))
            let rank = sqlite3_column_double(stmt, 5)
            let text = String(cString: sqlite3_column_text(stmt, 6))

            matches.append(MatchRow(
                docID: docID, segIndex: segIndex, time: time, label: label, snippet: snippet, bm25: rank, text: text
            ))
        }
        sqlite3_finalize(stmt)

        guard !matches.isEmpty else { return [] }

        return groupAndBuildDocuments(matches: matches, limit: limit)
    }

    // MARK: - Semantic Search (NLEmbedding)

    private func executeSemanticSearch(query: String, limit: Int) -> [SearchResultDocument] {
        guard let db, let sentenceEmbedding else {
            return []
        }

        // Fetch candidate segments (up to 400 segments)
        let sql = """
        SELECT
            s.document_id,
            s.segment_index,
            s.timestamp_seconds,
            s.timestamp_label,
            s.text
        FROM segments s
        JOIN documents d ON s.document_id = d.document_id
        ORDER BY d.last_modified DESC, s.id ASC
        LIMIT 400;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }

        struct Candidate {
            let docID: String
            let segIndex: Int
            let time: TimeInterval?
            let label: String?
            let text: String
            let distance: Double
        }

        var candidates: [Candidate] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let docID = String(cString: sqlite3_column_text(stmt, 0))
            let segIndex = Int(sqlite3_column_int(stmt, 1))
            let time: TimeInterval? = sqlite3_column_type(stmt, 2) != SQLITE_NULL ? sqlite3_column_double(stmt, 2) : nil
            let label: String? = sqlite3_column_type(stmt, 3) != SQLITE_NULL ? String(cString: sqlite3_column_text(stmt, 3)) : nil
            let text = String(cString: sqlite3_column_text(stmt, 4))

            let distance = sentenceEmbedding.distance(between: query, and: text)
            // Distance in NLEmbedding: 0.0 is identical, 2.0 is opposite.
            // Distances <= 1.25 indicate semantic relevance.
            if distance <= 1.25 {
                candidates.append(Candidate(
                    docID: docID, segIndex: segIndex, time: time, label: label, text: text, distance: distance
                ))
            }
        }
        sqlite3_finalize(stmt)

        candidates.sort { $0.distance < $1.distance }

        // Construct rows with synthetic snippets
        let rows = candidates.prefix(limit * 2).map { c -> MatchRow in
            let snippet = "<mark>\(c.text)</mark>"
            let score = 2.0 - c.distance
            return MatchRow(
                docID: c.docID,
                segIndex: c.segIndex,
                time: c.time,
                label: c.label,
                snippet: snippet,
                bm25: -score,
                text: c.text
            )
        }

        return groupAndBuildDocuments(matches: rows, limit: limit)
    }

    // MARK: - Hybrid Reranking (BM25 + Semantic Distance)

    private func rerankHybrid(results: [SearchResultDocument], query: String, limit: Int) -> [SearchResultDocument] {
        guard let sentenceEmbedding else {
            return Array(results.prefix(limit))
        }

        var rerankedDocs: [(doc: SearchResultDocument, hybridScore: Double)] = []

        for doc in results {
            var rerankedSegments: [SearchResultSegment] = []
            var bestSegScore: Double = -999

            for seg in doc.matchedSegments {
                let dist = sentenceEmbedding.distance(between: query, and: seg.text)
                // Normalize semantic similarity: 0.0 to 1.0
                let semanticSim = max(0.0, 1.0 - (dist / 2.0))
                // FTS5 BM25 score is negative: -1.0 to -10.0+ (more negative = better)
                let bm25Weight = min(10.0, max(0.0, -seg.score))
                // Combined hybrid score
                let combined = bm25Weight + (semanticSim * 3.5)

                rerankedSegments.append(SearchResultSegment(
                    id: seg.id,
                    segmentIndex: seg.segmentIndex,
                    timestamp: seg.timestamp,
                    timestampLabel: seg.timestampLabel,
                    text: seg.text,
                    snippet: seg.snippet,
                    score: combined
                ))

                if combined > bestSegScore {
                    bestSegScore = combined
                }
            }

            rerankedSegments.sort { $0.score > $1.score }
            let updatedDoc = SearchResultDocument(
                id: doc.id,
                url: doc.url,
                sessionURL: doc.sessionURL,
                sessionName: doc.sessionName,
                trackType: doc.trackType,
                sourceTitle: doc.sourceTitle,
                date: doc.date,
                totalMatchCount: doc.totalMatchCount,
                topScore: bestSegScore,
                topSnippet: rerankedSegments.first?.snippet ?? doc.topSnippet,
                matchedSegments: rerankedSegments
            )
            rerankedDocs.append((updatedDoc, bestSegScore))
        }

        rerankedDocs.sort { $0.hybridScore > $1.hybridScore }
        return Array(rerankedDocs.map(\.doc).prefix(limit))
    }

    // MARK: - Grouping Helper

    private func groupAndBuildDocuments(
        matches: [MatchRow],
        limit: Int
    ) -> [SearchResultDocument] {
        guard let db else { return [] }

        var grouped: [String: [MatchRow]] = [:]
        for m in matches {
            grouped[m.docID, default: []].append(m)
        }

        var results: [SearchResultDocument] = []

        var metaStmt: OpaquePointer?
        let metaSql = "SELECT session_id, session_name, track_type, source_title, file_path, last_modified FROM documents WHERE document_id = ?;"
        guard sqlite3_prepare_v2(db, metaSql, -1, &metaStmt, nil) == SQLITE_OK else { return [] }

        for (docID, segList) in grouped {
            sqlite3_reset(metaStmt)
            sqlite3_bind_text(metaStmt, 1, docID, -1, Self.transient)

            if sqlite3_step(metaStmt) == SQLITE_ROW {
                let sessionPath = String(cString: sqlite3_column_text(metaStmt, 0))
                let sessionName = String(cString: sqlite3_column_text(metaStmt, 1))
                let trackType = String(cString: sqlite3_column_text(metaStmt, 2))
                let sourceTitle = String(cString: sqlite3_column_text(metaStmt, 3))
                let filePath = String(cString: sqlite3_column_text(metaStmt, 4))
                let lastMod = sqlite3_column_double(metaStmt, 5)

                let fileURL = URL(fileURLWithPath: filePath)
                let sessionURL = URL(fileURLWithPath: sessionPath)
                let date = Date(timeIntervalSince1970: lastMod)

                let segResults = segList.map { item in
                    SearchResultSegment(
                        segmentIndex: item.segIndex,
                        timestamp: item.time,
                        timestampLabel: item.label,
                        text: item.text,
                        snippet: item.snippet,
                        score: item.bm25
                    )
                }

                // Best snippet is the one with highest BM25 (lowest negative number)
                let bestSnippet = segResults.first?.snippet ?? ""
                let bestScore = segResults.first?.score ?? 0

                results.append(SearchResultDocument(
                    id: docID,
                    url: fileURL,
                    sessionURL: sessionURL,
                    sessionName: sessionName,
                    trackType: trackType,
                    sourceTitle: sourceTitle,
                    date: date,
                    totalMatchCount: segResults.count,
                    topScore: bestScore,
                    topSnippet: bestSnippet,
                    matchedSegments: segResults
                ))
            }
        }
        sqlite3_finalize(metaStmt)

        // Sort by best score (lowest negative BM25)
        results.sort { $0.topScore < $1.topScore }
        return Array(results.prefix(limit))
    }

    // MARK: - Query Sanitizer for FTS5

    private func buildFTS5Query(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Match quoted phrases or words
        let pattern = "\"([^\"]+)\"|(\\S+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return ""
        }

        let nsString = trimmed as NSString
        let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: nsString.length))

        var tokens: [String] = []
        for match in matches {
            if match.range(at: 1).location != NSNotFound {
                let phrase = nsString.substring(with: match.range(at: 1))
                let clean = phrase.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    tokens.append("\"\(clean)\"")
                }
            } else if match.range(at: 2).location != NSNotFound {
                let word = nsString.substring(with: match.range(at: 2))
                if word == "OR" || word == "AND" || word == "NOT" {
                    tokens.append(word)
                } else {
                    let clean = word.filter { $0.isLetter || $0.isNumber }
                    if !clean.isEmpty {
                        tokens.append("\(clean)*")
                    }
                }
            }
        }

        return tokens.joined(separator: " ")
    }

    // MARK: - Text Highlighting Helpers

    public static func highlightSnippet(_ snippet: String, highlightColor: Color = .orange) -> AttributedString {
        var attr = AttributedString()
        let parts = snippet.components(separatedBy: "<mark>")
        for (i, part) in parts.enumerated() {
            if i == 0 {
                attr.append(AttributedString(part))
            } else {
                let sub = part.components(separatedBy: "</mark>")
                if sub.count == 2 {
                    var marked = AttributedString(sub[0])
                    marked.inlinePresentationIntent = .stronglyEmphasized
                    marked.foregroundColor = highlightColor
                    attr.append(marked)
                    attr.append(AttributedString(sub[1]))
                } else {
                    attr.append(AttributedString(part))
                }
            }
        }
        return attr
    }

    public static func highlightMatches(in text: String, query: String, highlightColor: Color = .orange) -> AttributedString {
        var attr = AttributedString(text)
        let words = query.components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty && $0.count > 1 && $0 != "AND" && $0 != "OR" && $0 != "NOT" }

        guard !words.isEmpty else { return attr }

        for word in words {
            var searchRange = attr.startIndex..<attr.endIndex
            while let range = attr[searchRange].range(of: word, options: .caseInsensitive) {
                attr[range].foregroundColor = highlightColor
                attr[range].inlinePresentationIntent = .stronglyEmphasized
                if range.upperBound < attr.endIndex {
                    searchRange = range.upperBound..<attr.endIndex
                } else {
                    break
                }
            }
        }
        return attr
    }
}
