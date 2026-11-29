import Foundation
import FoundationModels
import os

private let log = Logger(subsystem: "AudioCapture", category: "MeetingIntelligence")

public enum MeetingIntelligenceError: LocalizedError, Equatable, Sendable {
    case modelUnavailable(String)
    case emptyTranscript
    case transcriptTooShort(wordCount: Int)
    case contextWindowExceeded
    case guardrailBlocked(String)
    case generationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelUnavailable(let reason):
            reason
        case .emptyTranscript:
            "This recording does not have any transcript text to summarize."
        case .transcriptTooShort(let wordCount):
            "Transcript is very short (\(wordCount) words). Click Generate Brief manually if you still want a summary."
        case .contextWindowExceeded:
            "A transcript segment exceeded the on-device model context window even after splitting."
        case .guardrailBlocked(let detail):
            "On-device content guardrails blocked generation: \(detail)"
        case .generationFailed(let detail):
            "Brief generation failed: \(detail)"
        }
    }
}

public struct BriefProgressUpdate: Sendable, Equatable {
    public let stage: String
    public let partial: PartialMeetingBrief?

    public init(stage: String, partial: PartialMeetingBrief? = nil) {
        self.stage = stage
        self.partial = partial
    }
}

public protocol BriefGenerating: Sendable {
    func availability() -> BriefModelAvailability
    func generateSinglePass(
        transcript: String,
        scratchpadContext: String?,
        template: BriefTemplate,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload
    func extractChunkDigest(
        chunkText: String,
        template: BriefTemplate
    ) async throws -> ChunkDigestPayload
    func reduceDigests(
        digests: [ChunkDigestPayload],
        scratchpadContext: String?,
        template: BriefTemplate,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload
}

// MARK: - FoundationModels @Generable Schemas

@Generable
struct FMDecision {
    @Guide(description: "Concise statement of the decision agreed upon")
    let text: String
    @Guide(description: "Short rationale or context behind the decision, or empty string if none")
    let rationale: String
    @Guide(description: "Approximate timestamp in seconds from the transcript where this decision occurred, or -1 if unknown")
    let timestampSeconds: Double
}

@Generable
struct FMActionItem {
    @Guide(description: "Concrete follow-up task in imperative voice")
    let task: String
    @Guide(description: "Responsible person name, 'You', or 'Unassigned'")
    let owner: String
    @Guide(description: "Timestamp in seconds from the transcript where this action item was discussed, or 0 if unknown")
    let timestampSeconds: Double
}

@Generable
struct FMChunkDigest {
    @Guide(description: "3 to 6 concise factual bullet points from this portion of the meeting")
    let keyPoints: [String]
    @Guide(description: "Explicit decisions made in this segment")
    let decisions: [FMDecision]
    @Guide(description: "Follow-up tasks or commitments mentioned in this segment")
    let actionItems: [FMActionItem]
    @Guide(description: "Unresolved questions raised in this segment")
    let openQuestions: [String]
}

@Generable
struct FMMeetingBrief {
    @Guide(description: "2 to 3 sentence executive overview of the meeting and its outcome")
    let summary: String
    @Guide(description: "Key decisions agreed upon during the meeting")
    let decisions: [FMDecision]
    @Guide(description: "Concrete follow-up tasks extracted from the meeting")
    let actionItems: [FMActionItem]
    @Guide(description: "Unresolved questions or topics deferred to later")
    let openQuestions: [String]
    @Guide(description: "Key takeaways fused or expanded from the user's live scratchpad notes, or empty if no notes were provided")
    let scratchpadHighlights: [String]
}

// MARK: - FoundationModels Generator

public struct FoundationModelsBriefGenerator: BriefGenerating {
    public init() {}

    public func availability() -> BriefModelAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(
                    reason: "This Mac is not eligible for Apple Intelligence.",
                    canOpenSettings: false
                )
            case .appleIntelligenceNotEnabled:
                return .unavailable(
                    reason: "Enable Apple Intelligence in System Settings to generate local meeting briefs.",
                    canOpenSettings: true
                )
            case .modelNotReady:
                return .unavailable(
                    reason: "The on-device Apple Intelligence model is still downloading or preparing.",
                    canOpenSettings: true
                )
            @unknown default:
                return .unavailable(
                    reason: "Apple Intelligence is currently unavailable on this Mac.",
                    canOpenSettings: true
                )
            }
        }
    }

    public func generateSinglePass(
        transcript: String,
        scratchpadContext: String?,
        template: BriefTemplate,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload {
        let instructions = """
        You are an expert local meeting analyst. Never invent facts, owners, or timestamps.
        Timestamps in the transcript look like [HH:MM:SS] or [MM:SS]; convert them accurately to total seconds (e.g. [02:30] = 150, [01:02:00] = 3720).
        \(template.promptGuidance)
        If the user provided Live Scratchpad notes or bookmarks, treat them as high-priority user intent and synthesize them with surrounding transcript context.
        """

        let prompt = buildSynthesisPrompt(
            bodyTitle: "Transcript",
            body: transcript,
            scratchpadContext: scratchpadContext,
            template: template
        )

        return try await streamBrief(instructions: instructions, prompt: prompt, onPartial: onPartial)
    }

    public func extractChunkDigest(
        chunkText: String,
        template: BriefTemplate
    ) async throws -> ChunkDigestPayload {
        let instructions = """
        You extract structured facts from one chronological segment of a meeting transcript.
        Be factual, concise, and preserve accurate timestamps in seconds from [HH:MM:SS] or [MM:SS] markers.
        \(template.promptGuidance)
        """

        let prompt = """
        Extract the key points, decisions, action items, and open questions from this transcript segment:

        \(chunkText)
        """

        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(to: prompt, generating: FMChunkDigest.self)
            let digest = response.content
            return ChunkDigestPayload(
                keyPoints: digest.keyPoints.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
                decisions: digest.decisions.map(Self.mapDecision),
                actionItems: digest.actionItems.map(Self.mapActionItem),
                openQuestions: digest.openQuestions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            )
        } catch {
            throw mapGenerationError(error)
        }
    }

    public func reduceDigests(
        digests: [ChunkDigestPayload],
        scratchpadContext: String?,
        template: BriefTemplate,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload {
        let instructions = """
        You synthesize sequential meeting segment digests and the user's Live Scratchpad notes into one unified, deduplicated Meeting Brief.
        Preserve exact timestamps in seconds and avoid repeating identical decisions or action items.
        \(template.promptGuidance)
        """

        var digestTextParts: [String] = []
        for (index, digest) in digests.enumerated() {
            var block: [String] = ["### Segment \(index + 1)"]
            if !digest.keyPoints.isEmpty {
                block.append("Key Points:\n" + digest.keyPoints.map { "- \($0)" }.joined(separator: "\n"))
            }
            if !digest.decisions.isEmpty {
                let dLines = digest.decisions.map { d in
                    let stamp = d.formattedTimestamp.map { "[\($0)] " } ?? ""
                    let sec = d.timestampSeconds.map { " (\($0)s)" } ?? ""
                    let rationale = d.rationale.map { " — \($0)" } ?? ""
                    return "- \(stamp)\(d.text)\(rationale)\(sec)"
                }
                block.append("Decisions:\n" + dLines.joined(separator: "\n"))
            }
            if !digest.actionItems.isEmpty {
                let aLines = digest.actionItems.map { a in
                    "- [\(a.formattedTimestamp)] (\(Int(a.timestampSeconds))s) \(a.owner): \(a.task)"
                }
                block.append("Action Items:\n" + aLines.joined(separator: "\n"))
            }
            if !digest.openQuestions.isEmpty {
                block.append("Open Questions:\n" + digest.openQuestions.map { "- \($0)" }.joined(separator: "\n"))
            }
            digestTextParts.append(block.joined(separator: "\n"))
        }

        let prompt = buildSynthesisPrompt(
            bodyTitle: "Segment Digests",
            body: digestTextParts.joined(separator: "\n\n"),
            scratchpadContext: scratchpadContext,
            template: template
        )

        return try await streamBrief(instructions: instructions, prompt: prompt, onPartial: onPartial)
    }

    private func streamBrief(
        instructions: String,
        prompt: String,
        onPartial: @Sendable (PartialMeetingBrief) async -> Void
    ) async throws -> MeetingBriefPayload {
        do {
            let session = LanguageModelSession(instructions: instructions)
            let stream = session.streamResponse(to: prompt, generating: FMMeetingBrief.self)

            for try await snapshot in stream {
                try Task.checkCancellation()
                let mapped = Self.mapPartial(snapshot.content)
                await onPartial(mapped)
            }

            let finalResponse = try await stream.collect()
            return Self.mapBrief(finalResponse.content)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If stream.collect() fails after partial delivery or directly, map error cleanly.
            throw mapGenerationError(error)
        }
    }

    private func buildSynthesisPrompt(
        bodyTitle: String,
        body: String,
        scratchpadContext: String?,
        template: BriefTemplate
    ) -> String {
        var sections: [String] = ["Template Style: \(template.rawValue)"]
        if let scratchpadContext, !scratchpadContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("""
            User Live Scratchpad & Bookmarks (high-priority user intent — fuse and expand with transcript context):
            \(scratchpadContext)
            """)
        }
        sections.append("""
        \(bodyTitle):
        \(body)
        """)
        return sections.joined(separator: "\n\n")
    }

    private static func mapDecision(_ d: FMDecision) -> BriefDecision {
        let cleanText = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRationale = d.rationale.trimmingCharacters(in: .whitespacesAndNewlines)
        return BriefDecision(
            text: cleanText,
            rationale: cleanRationale.isEmpty ? nil : cleanRationale,
            timestampSeconds: d.timestampSeconds >= 0 ? d.timestampSeconds : nil
        )
    }

    private static func mapActionItem(_ item: FMActionItem) -> BriefActionItem {
        let cleanTask = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOwner = item.owner.trimmingCharacters(in: .whitespacesAndNewlines)
        return BriefActionItem(
            task: cleanTask,
            owner: cleanOwner.isEmpty ? "Unassigned" : cleanOwner,
            timestampSeconds: max(0, item.timestampSeconds)
        )
    }

    private static func mapBrief(_ brief: FMMeetingBrief) -> MeetingBriefPayload {
        MeetingBriefPayload(
            summary: brief.summary.trimmingCharacters(in: .whitespacesAndNewlines),
            decisions: brief.decisions
                .map(mapDecision)
                .filter { !$0.text.isEmpty },
            actionItems: brief.actionItems
                .map(mapActionItem)
                .filter { !$0.task.isEmpty },
            openQuestions: brief.openQuestions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            scratchpadHighlights: brief.scratchpadHighlights
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    private static func mapPartial(_ partial: FMMeetingBrief.PartiallyGenerated) -> PartialMeetingBrief {
        let decisions: [BriefDecision] = (partial.decisions ?? []).compactMap { item in
            guard let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return nil
            }
            let rationale = item.rationale?.trimmingCharacters(in: .whitespacesAndNewlines)
            let seconds = item.timestampSeconds
            return BriefDecision(
                text: text,
                rationale: rationale?.isEmpty == true ? nil : rationale,
                timestampSeconds: (seconds ?? -1) >= 0 ? seconds : nil
            )
        }

        let actions: [BriefActionItem] = (partial.actionItems ?? []).compactMap { item in
            guard let task = item.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty else {
                return nil
            }
            let owner = item.owner?.trimmingCharacters(in: .whitespacesAndNewlines)
            return BriefActionItem(
                task: task,
                owner: owner?.isEmpty == false ? owner! : "Unassigned",
                timestampSeconds: max(0, item.timestampSeconds ?? 0)
            )
        }

        return PartialMeetingBrief(
            summary: partial.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
            decisions: decisions,
            actionItems: actions,
            openQuestions: (partial.openQuestions ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            scratchpadHighlights: (partial.scratchpadHighlights ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    private func mapGenerationError(_ error: Error) -> MeetingIntelligenceError {
        if let existing = error as? MeetingIntelligenceError {
            return existing
        }
        if let genError = error as? LanguageModelSession.GenerationError {
            switch genError {
            case .exceededContextWindowSize:
                return .contextWindowExceeded
            case .guardrailViolation(let ctx):
                return .guardrailBlocked(ctx.debugDescription)
            case .refusal(_, let ctx):
                return .guardrailBlocked(ctx.debugDescription)
            case .assetsUnavailable(let ctx):
                return .modelUnavailable("Apple Intelligence model assets are unavailable: \(ctx.debugDescription)")
            case .rateLimited:
                return .generationFailed("On-device model is temporarily rate-limited. Please retry in a moment.")
            case .concurrentRequests:
                return .generationFailed("Another on-device synthesis request is already in progress.")
            case .decodingFailure(let ctx):
                return .generationFailed("Could not parse structured output (\(ctx.debugDescription)).")
            case .unsupportedGuide(let ctx):
                return .generationFailed("Unsupported generation guide: \(ctx.debugDescription)")
            case .unsupportedLanguageOrLocale(let ctx):
                return .generationFailed("Unsupported language or locale: \(ctx.debugDescription)")
            @unknown default:
                return .generationFailed(genError.localizedDescription)
            }
        }
        return .generationFailed(error.localizedDescription)
    }
}

// MARK: - Map-Reduce Orchestrator Actor

public actor MeetingIntelligenceService {
    public static let shared = MeetingIntelligenceService()

    public static let minimumAutoWordCount = 35
    private static let minSplitChunkChars = 800

    private let generator: any BriefGenerating
    private let maxChunkChars: Int
    private var inFlightSessions: Set<URL> = []

    public init(
        generator: any BriefGenerating = FoundationModelsBriefGenerator(),
        maxChunkChars: Int = TranscriptChunker.defaultMaxChunkChars
    ) {
        self.generator = generator
        self.maxChunkChars = maxChunkChars
    }

    public nonisolated func modelAvailability() -> BriefModelAvailability {
        generator.availability()
    }

    public func isGenerating(session: URL) -> Bool {
        inFlightSessions.contains(session.standardizedFileURL)
    }

    public func generateBrief(
        session: URL,
        transcript: String,
        scratchpadContext: String?,
        template: BriefTemplate,
        allowShortTranscript: Bool = true,
        onProgress: @Sendable (BriefProgressUpdate) async -> Void = { _ in }
    ) async throws -> MeetingBrief {
        let normalizedSession = session.standardizedFileURL
        guard !inFlightSessions.contains(normalizedSession) else {
            throw MeetingIntelligenceError.generationFailed("Brief generation is already running for this session.")
        }

        let availability = generator.availability()
        guard availability.isAvailable else {
            if case .unavailable(let reason, _) = availability {
                throw MeetingIntelligenceError.modelUnavailable(reason)
            }
            throw MeetingIntelligenceError.modelUnavailable("Apple Intelligence is unavailable.")
        }

        let cleanTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTranscript.isEmpty else {
            throw MeetingIntelligenceError.emptyTranscript
        }

        let words = TranscriptChunker.wordCount(in: cleanTranscript)
        if !allowShortTranscript && words < Self.minimumAutoWordCount {
            throw MeetingIntelligenceError.transcriptTooShort(wordCount: words)
        }

        inFlightSessions.insert(normalizedSession)
        defer { inFlightSessions.remove(normalizedSession) }

        let hash = MeetingBriefFormatter.transcriptHash(transcript: cleanTranscript, scratchpadText: scratchpadContext)
        let chunks = TranscriptChunker.chunk(transcript: cleanTranscript, maxChunkChars: maxChunkChars)
        var warnings: [String] = []

        if chunks.count <= 1 {
            await onProgress(BriefProgressUpdate(stage: "Synthesizing brief on-device…"))
            do {
                let payload = try await generateSinglePassWithOverflowRecovery(
                    transcript: chunks.first ?? cleanTranscript,
                    scratchpadContext: scratchpadContext,
                    template: template,
                    warnings: &warnings,
                    onProgress: onProgress
                )
                return buildBrief(payload: payload, template: template, hash: hash, warnings: warnings)
            } catch is CancellationError {
                throw CancellationError()
            }
        }

        // Multi-chunk Map-Reduce pipeline
        let digests = try await runMapPass(
            chunks: chunks,
            template: template,
            warnings: &warnings,
            onProgress: onProgress
        )

        try Task.checkCancellation()
        await onProgress(BriefProgressUpdate(stage: "Combining \(digests.count) section digest(s) with notes…"))

        let finalPayload = try await reduceWithCompaction(
            digests: digests,
            scratchpadContext: scratchpadContext,
            template: template,
            warnings: &warnings,
            onProgress: onProgress
        )

        log.info("Generated Map-Reduce brief for \(normalizedSession.lastPathComponent, privacy: .public) across \(chunks.count) chunks")
        return buildBrief(payload: finalPayload, template: template, hash: hash, warnings: warnings)
    }

    private func generateSinglePassWithOverflowRecovery(
        transcript: String,
        scratchpadContext: String?,
        template: BriefTemplate,
        warnings: inout [String],
        onProgress: @Sendable (BriefProgressUpdate) async -> Void
    ) async throws -> MeetingBriefPayload {
        do {
            return try await generator.generateSinglePass(
                transcript: transcript,
                scratchpadContext: scratchpadContext,
                template: template
            ) { partial in
                await onProgress(BriefProgressUpdate(stage: "Streaming brief…", partial: partial))
            }
        } catch MeetingIntelligenceError.contextWindowExceeded {
            guard let (left, right) = TranscriptChunker.splitInHalf(transcript) else {
                throw MeetingIntelligenceError.contextWindowExceeded
            }
            let digests = try await runMapPass(
                chunks: [left, right],
                template: template,
                warnings: &warnings,
                onProgress: onProgress
            )
            return try await reduceWithCompaction(
                digests: digests,
                scratchpadContext: scratchpadContext,
                template: template,
                warnings: &warnings,
                onProgress: onProgress
            )
        }
    }

    private func runMapPass(
        chunks: [String],
        template: BriefTemplate,
        warnings: inout [String],
        onProgress: @Sendable (BriefProgressUpdate) async -> Void
    ) async throws -> [ChunkDigestPayload] {
        var digests: [ChunkDigestPayload] = []
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            await onProgress(BriefProgressUpdate(stage: "Analyzing part \(index + 1) of \(chunks.count)…"))
            let extracted = try await extractChunkResiliently(
                chunk: chunk,
                partLabel: "part \(index + 1)",
                template: template,
                warnings: &warnings
            )
            digests.append(contentsOf: extracted)
        }

        if digests.isEmpty {
            throw MeetingIntelligenceError.guardrailBlocked("All transcript segments were filtered by on-device guardrails.")
        }
        return digests
    }

    private func extractChunkResiliently(
        chunk: String,
        partLabel: String,
        template: BriefTemplate,
        warnings: inout [String]
    ) async throws -> [ChunkDigestPayload] {
        try Task.checkCancellation()
        do {
            let digest = try await generator.extractChunkDigest(chunkText: chunk, template: template)
            return [digest]
        } catch is CancellationError {
            throw CancellationError()
        } catch MeetingIntelligenceError.contextWindowExceeded {
            guard chunk.count > Self.minSplitChunkChars,
                  let (left, right) = TranscriptChunker.splitInHalf(chunk) else {
                warnings.append("Skipped \(partLabel) because it exceeded the model context limit.")
                return []
            }
            let leftDigests = try await extractChunkResiliently(
                chunk: left,
                partLabel: "\(partLabel)a",
                template: template,
                warnings: &warnings
            )
            let rightDigests = try await extractChunkResiliently(
                chunk: right,
                partLabel: "\(partLabel)b",
                template: template,
                warnings: &warnings
            )
            return leftDigests + rightDigests
        } catch MeetingIntelligenceError.guardrailBlocked(let detail) {
            log.warning("Guardrail skipped \(partLabel): \(detail, privacy: .public)")
            warnings.append("Skipped \(partLabel) due to on-device content guardrails.")
            return []
        }
    }

    private func reduceWithCompaction(
        digests: [ChunkDigestPayload],
        scratchpadContext: String?,
        template: BriefTemplate,
        warnings: inout [String],
        onProgress: @Sendable (BriefProgressUpdate) async -> Void
    ) async throws -> MeetingBriefPayload {
        do {
            return try await generator.reduceDigests(
                digests: digests,
                scratchpadContext: scratchpadContext,
                template: template
            ) { partial in
                await onProgress(BriefProgressUpdate(stage: "Streaming brief…", partial: partial))
            }
        } catch MeetingIntelligenceError.contextWindowExceeded where digests.count > 1 {
            // Hierarchical compaction if there were very many chunks (e.g. multi-hour meeting).
            let mid = digests.count / 2
            let left = Array(digests[..<mid])
            let right = Array(digests[mid...])
            let leftPayload = try await reduceWithCompaction(
                digests: left,
                scratchpadContext: nil,
                template: template,
                warnings: &warnings,
                onProgress: onProgress
            )
            let rightPayload = try await reduceWithCompaction(
                digests: right,
                scratchpadContext: nil,
                template: template,
                warnings: &warnings,
                onProgress: onProgress
            )
            let mergedDigests = [
                ChunkDigestPayload(
                    keyPoints: [leftPayload.summary],
                    decisions: leftPayload.decisions,
                    actionItems: leftPayload.actionItems,
                    openQuestions: leftPayload.openQuestions
                ),
                ChunkDigestPayload(
                    keyPoints: [rightPayload.summary],
                    decisions: rightPayload.decisions,
                    actionItems: rightPayload.actionItems,
                    openQuestions: rightPayload.openQuestions
                )
            ]
            warnings.append("Used hierarchical compaction for a long recording.")
            return try await generator.reduceDigests(
                digests: mergedDigests,
                scratchpadContext: scratchpadContext,
                template: template
            ) { partial in
                await onProgress(BriefProgressUpdate(stage: "Streaming brief…", partial: partial))
            }
        }
    }

    private func buildBrief(
        payload: MeetingBriefPayload,
        template: BriefTemplate,
        hash: String,
        warnings: [String]
    ) -> MeetingBrief {
        MeetingBrief(
            template: template,
            generatedAt: Date(),
            transcriptHash: hash,
            summary: payload.summary,
            decisions: payload.decisions,
            actionItems: payload.actionItems,
            openQuestions: payload.openQuestions,
            scratchpadHighlights: payload.scratchpadHighlights,
            warnings: warnings
        )
    }
}
