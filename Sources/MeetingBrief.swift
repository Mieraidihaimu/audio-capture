import CryptoKit
import Foundation

public enum BriefTemplate: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case executiveBrief = "Executive Brief"
    case oneOnOne = "1:1 Sync"
    case engineeringStandup = "Engineering Standup"
    case scratchpadExpansion = "Scratchpad Expansion"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .executiveBrief: "doc.text.magnifyingglass"
        case .oneOnOne: "person.2"
        case .engineeringStandup: "wrench.and.screwdriver"
        case .scratchpadExpansion: "note.text.badge.plus"
        }
    }

    public var description: String {
        switch self {
        case .executiveBrief:
            "Balanced summary of outcomes, decisions, action items, and open questions."
        case .oneOnOne:
            "Focuses on feedback, career/growth topics, commitments, and follow-ups."
        case .engineeringStandup:
            "Highlights progress, technical blockers, architecture decisions, and owners."
        case .scratchpadExpansion:
            "Expands your live scratchpad notes using verified details from the transcript."
        }
    }

    public var promptGuidance: String {
        switch self {
        case .executiveBrief:
            "Produce a crisp executive brief emphasizing business or project outcomes, concrete decisions, owners, and unresolved questions."
        case .oneOnOne:
            "Focus on 1:1 sync themes: alignment, feedback, blockers, coaching/career points, and explicit commitments made by each participant."
        case .engineeringStandup:
            "Focus on engineering details: shipped work, active blockers, technical trade-offs, system architecture decisions, and assigned follow-up tasks."
        case .scratchpadExpansion:
            "Treat the user's Live Scratchpad notes as the primary outline. Expand each note with concrete context, quotes, timestamps, and follow-up actions from the transcript."
        }
    }
}

public struct BriefDecision: Identifiable, Codable, Equatable, Sendable, Hashable {
    public let id: UUID
    public let text: String
    public let rationale: String?
    public let timestampSeconds: Double?

    public init(
        id: UUID = UUID(),
        text: String,
        rationale: String? = nil,
        timestampSeconds: Double? = nil
    ) {
        self.id = id
        self.text = text
        self.rationale = rationale
        self.timestampSeconds = timestampSeconds
    }

    public var formattedTimestamp: String? {
        guard let timestampSeconds, timestampSeconds >= 0 else { return nil }
        return MeetingBriefFormatter.formatTimestamp(timestampSeconds)
    }
}

public struct BriefActionItem: Identifiable, Codable, Equatable, Sendable, Hashable {
    public let id: UUID
    public let task: String
    public let owner: String
    public let timestampSeconds: Double

    public init(
        id: UUID = UUID(),
        task: String,
        owner: String,
        timestampSeconds: Double
    ) {
        self.id = id
        self.task = task
        self.owner = owner
        self.timestampSeconds = max(0, timestampSeconds)
    }

    public var formattedTimestamp: String {
        MeetingBriefFormatter.formatTimestamp(timestampSeconds)
    }
}

public struct MeetingBrief: Codable, Equatable, Sendable {
    public var version: Int = 1
    public let template: BriefTemplate
    public let generatedAt: Date
    public let transcriptHash: String
    public let summary: String
    public let decisions: [BriefDecision]
    public let actionItems: [BriefActionItem]
    public let openQuestions: [String]
    public let scratchpadHighlights: [String]
    public let warnings: [String]

    public init(
        version: Int = 1,
        template: BriefTemplate,
        generatedAt: Date = Date(),
        transcriptHash: String,
        summary: String,
        decisions: [BriefDecision],
        actionItems: [BriefActionItem],
        openQuestions: [String],
        scratchpadHighlights: [String] = [],
        warnings: [String] = []
    ) {
        self.version = version
        self.template = template
        self.generatedAt = generatedAt
        self.transcriptHash = transcriptHash
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.scratchpadHighlights = scratchpadHighlights
        self.warnings = warnings
    }
}

public struct PartialMeetingBrief: Sendable, Equatable {
    public var summary: String?
    public var decisions: [BriefDecision]
    public var actionItems: [BriefActionItem]
    public var openQuestions: [String]
    public var scratchpadHighlights: [String]

    public init(
        summary: String? = nil,
        decisions: [BriefDecision] = [],
        actionItems: [BriefActionItem] = [],
        openQuestions: [String] = [],
        scratchpadHighlights: [String] = []
    ) {
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.scratchpadHighlights = scratchpadHighlights
    }
}

public enum BriefModelAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String, canOpenSettings: Bool)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

public struct ChunkDigestPayload: Codable, Sendable, Equatable {
    public let keyPoints: [String]
    public let decisions: [BriefDecision]
    public let actionItems: [BriefActionItem]
    public let openQuestions: [String]

    public init(
        keyPoints: [String],
        decisions: [BriefDecision],
        actionItems: [BriefActionItem],
        openQuestions: [String]
    ) {
        self.keyPoints = keyPoints
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
    }
}

public struct MeetingBriefPayload: Sendable, Equatable {
    public let summary: String
    public let decisions: [BriefDecision]
    public let actionItems: [BriefActionItem]
    public let openQuestions: [String]
    public let scratchpadHighlights: [String]

    public init(
        summary: String,
        decisions: [BriefDecision],
        actionItems: [BriefActionItem],
        openQuestions: [String],
        scratchpadHighlights: [String] = []
    ) {
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.scratchpadHighlights = scratchpadHighlights
    }
}

public enum TranscriptChunker {
    /// Conservative budget (~2,100 tokens at ~3.5 chars/token) leaving headroom for instructions and @Generable schema.
    public static let defaultMaxChunkChars = 7_500

    public static func wordCount(in text: String) -> Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }

    public static func chunk(transcript: String, maxChunkChars: Int = defaultMaxChunkChars) -> [String] {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(400, maxChunkChars)
        if trimmed.count <= limit {
            return [trimmed]
        }

        let lines = trimmed.components(separatedBy: .newlines)
        var chunks: [String] = []
        var currentLines: [String] = []
        var currentLength = 0

        for line in lines {
            let cleanLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanLine.isEmpty else { continue }

            // If a single line itself exceeds the chunk budget, flush current and split on word boundaries.
            if cleanLine.count > limit {
                if !currentLines.isEmpty {
                    chunks.append(currentLines.joined(separator: "\n"))
                    currentLines.removeAll(keepingCapacity: true)
                    currentLength = 0
                }
                chunks.append(contentsOf: splitOversizedLine(cleanLine, maxChars: limit))
                continue
            }

            let addition = currentLines.isEmpty ? cleanLine.count : cleanLine.count + 1
            if currentLength + addition > limit, !currentLines.isEmpty {
                chunks.append(currentLines.joined(separator: "\n"))
                currentLines = [cleanLine]
                currentLength = cleanLine.count
            } else {
                currentLines.append(cleanLine)
                currentLength += addition
            }
        }

        if !currentLines.isEmpty {
            chunks.append(currentLines.joined(separator: "\n"))
        }
        return chunks
    }

    /// Splits an oversized chunk roughly in half along line or word boundaries for context-overflow recovery.
    public static func splitInHalf(_ text: String) -> (String, String)? {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if lines.count >= 2 {
            let mid = lines.count / 2
            let first = lines[..<mid].joined(separator: "\n")
            let second = lines[mid...].joined(separator: "\n")
            if !first.isEmpty && !second.isEmpty {
                return (first, second)
            }
        }

        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard words.count >= 4 else { return nil }
        let mid = words.count / 2
        let first = words[..<mid].joined(separator: " ")
        let second = words[mid...].joined(separator: " ")
        return (first, second)
    }

    private static func splitOversizedLine(_ line: String, maxChars: Int) -> [String] {
        let words = line.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return [] }
        var parts: [String] = []
        var buffer = ""

        for word in words {
            let wordStr = String(word)
            if buffer.isEmpty {
                buffer = wordStr
            } else if buffer.count + 1 + wordStr.count <= maxChars {
                buffer += " " + wordStr
            } else {
                parts.append(buffer)
                buffer = wordStr
            }
        }
        if !buffer.isEmpty {
            parts.append(buffer)
        }
        return parts
    }
}

public enum MeetingBriefFormatter {
    public static func transcriptHash(transcript: String, scratchpadText: String?) -> String {
        let normalizedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedScratchpad = (scratchpadText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = normalizedTranscript + "\n---SCRATCHPAD---\n" + normalizedScratchpad
        let digest = SHA256.hash(data: Data(combined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func formatTimestamp(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func markdown(
        for brief: MeetingBrief,
        title: String,
        date: Date,
        sessionName: String
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        var lines: [String] = [
            "# Meeting Brief: \(title)",
            "",
            "- **Date:** \(formatter.string(from: date))",
            "- **Session:** \(sessionName)",
            "- **Style:** \(brief.template.rawValue)",
            "",
            "## Executive Summary",
            brief.summary,
            ""
        ]

        if !brief.scratchpadHighlights.isEmpty {
            lines.append("## Scratchpad Highlights")
            for item in brief.scratchpadHighlights {
                lines.append("- \(item)")
            }
            lines.append("")
        }

        if !brief.decisions.isEmpty {
            lines.append("## Key Decisions")
            for decision in brief.decisions {
                let stamp = decision.formattedTimestamp.map { " `[\($0)]`" } ?? ""
                if let rationale = decision.rationale, !rationale.isEmpty {
                    lines.append("- **\(decision.text)**\(stamp) — \(rationale)")
                } else {
                    lines.append("- \(decision.text)\(stamp)")
                }
            }
            lines.append("")
        }

        if !brief.actionItems.isEmpty {
            lines.append("## Action Items")
            for item in brief.actionItems {
                lines.append("- [ ] **\(item.owner):** \(item.task) `[\(item.formattedTimestamp)]`")
            }
            lines.append("")
        }

        if !brief.openQuestions.isEmpty {
            lines.append("## Open Questions")
            for question in brief.openQuestions {
                lines.append("- \(question)")
            }
            lines.append("")
        }

        if !brief.warnings.isEmpty {
            lines.append("## Notes")
            for warning in brief.warnings {
                lines.append("- _\(warning)_")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    public static func searchableText(for brief: MeetingBrief) -> String {
        var parts: [String] = [brief.summary]
        parts.append(contentsOf: brief.scratchpadHighlights)
        for d in brief.decisions {
            if let stamp = d.formattedTimestamp {
                parts.append("[\(stamp)] \(d.text) \(d.rationale ?? "")")
            } else {
                parts.append("\(d.text) \(d.rationale ?? "")")
            }
        }
        for a in brief.actionItems {
            parts.append("[\(a.formattedTimestamp)] \(a.owner): \(a.task)")
        }
        parts.append(contentsOf: brief.openQuestions)
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}
