import Foundation

/// Live text from a streaming engine, then an authoritative revision of each finished segment.
///
/// - Partial results are published as `StoredSegment(isFinal: false)` under one stable id per segment.
/// - When the engine finalizes a segment, its audio is re-decoded by the `SegmentRefiner` (Whisper) with a
///   vocabulary prompt, and the same segment is re-published with the refined text and `isFinal: true`.
/// - With no refiner, or if refinement fails, is rejected by `RefinementGuard` or runs past its deadline,
///   the engine's own text is published as final. Refinement is an upgrade, never a dependency.
public final class HybridTranscriber {
    public let eventID: UUID
    public let speaker: String
    public var minimumRefineSeconds = 0.6
    /// Extra audio decoded before / after a segment so Whisper does not clip word edges.
    public var refineLeadPadding = 0.15
    public var refineTrailPadding = 0.15
    /// Also give Whisper the previous segment's text as context; short segments decoded alone lose it.
    public var usePreviousTextAsContext = true
    /// A refinement that has not started within this long after the segment finalized is skipped.
    public var refineDeadline: TimeInterval = 20

    private let engine: LiveEngine
    private let refiner: SegmentRefiner?
    private let glossary: Glossary
    private let timeOffset: Double
    private let ring: AudioRing
    private let emit: (StoredSegment) -> Void

    private let lock = NSLock()
    private var openID: UUID?
    private var openCreatedAt = Date()
    private var lastFinalText: String?
    private var refineChain: Task<Void, Never>?

    public init(eventID: UUID, speaker: String, engine: LiveEngine, refiner: SegmentRefiner? = nil,
                glossary: Glossary = Glossary(), timeOffset: Double = 0, ringSeconds: Double = 120,
                emit: @escaping (StoredSegment) -> Void) {
        self.eventID = eventID
        self.speaker = speaker
        self.engine = engine
        self.refiner = refiner
        self.glossary = glossary
        self.timeOffset = timeOffset
        self.ring = AudioRing(capacitySeconds: ringSeconds)
        self.emit = emit
    }

    public func start() async throws {
        engine.onUpdate = { [weak self] update in self?.handle(update) }
        try await engine.start(glossary: glossary.terms)
    }

    /// 16 kHz mono Float samples.
    public func append(samples: [Float]) {
        ring.append(samples)
        engine.append(samples: samples)
    }

    /// Flushes the engine and waits for every queued refinement.
    public func stop() async {
        await engine.finish()
        let chain = lock.withLock { refineChain }
        await chain?.value
    }

    // MARK: - Engine updates

    private func handle(_ update: LiveUpdate) {
        let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        if text.isEmpty {
            // An empty final just closes whatever was open.
            if update.isFinal { openID = nil }
            lock.unlock(); return
        }
        let id = openID ?? UUID()
        if openID == nil { openCreatedAt = Date() }
        let createdAt = openCreatedAt
        openID = update.isFinal ? nil : id
        lock.unlock()

        let canRefine = update.isFinal && (refiner?.isAvailable ?? false)
            && (update.end - update.start) >= minimumRefineSeconds
        var segment = StoredSegment(id: id, eventID: eventID, startTime: update.start + timeOffset,
                                    endTime: update.end + timeOffset, text: text, speaker: speaker,
                                    isFinal: update.isFinal && !canRefine, createdAt: createdAt)
        if segment.isFinal { lock.withLock { lastFinalText = text } }
        emit(segment)
        guard canRefine else { return }

        segment.isFinal = false
        enqueueRefinement(for: segment, liveStart: update.start, liveEnd: update.end)
    }

    // MARK: - Refinement

    private func enqueueRefinement(for pending: StoredSegment, liveStart: Double, liveEnd: Double) {
        let queuedAt = Date()
        lock.lock()
        let previous = refineChain
        refineChain = Task { [weak self] in
            await previous?.value
            await self?.refine(pending, liveStart: liveStart, liveEnd: liveEnd, queuedAt: queuedAt)
        }
        lock.unlock()
    }

    private func refine(_ pending: StoredSegment, liveStart: Double, liveEnd: Double, queuedAt: Date) async {
        var final = pending
        final.isFinal = true
        defer {
            lock.withLock { lastFinalText = final.text }
            emit(final)
        }

        guard let refiner, Date().timeIntervalSince(queuedAt) <= refineDeadline,
              let audio = ring.slice(from: max(0, liveStart - refineLeadPadding), to: liveEnd + refineTrailPadding) else {
            AppLogger.shared.log(.debug, .transcription, "refinement skipped (deadline or audio unavailable)")
            return
        }
        do {
            let previous = lock.withLock { lastFinalText }
            var prompt = glossary.whisperPrompt()
            if usePreviousTextAsContext, let previous, !previous.isEmpty {
                prompt += (prompt.isEmpty ? "" : ". ") + String(previous.suffix(200))
            }
            let refined = try await refiner.refine(samples: audio, sampleRate: ring.sampleRate, prompt: prompt)
            let trimmed = OverlapTrimmer.trimLeading(refined: refined, previous: lock.withLock { lastFinalText }, live: pending.text)
            let choice = RefinementGuard.choose(live: pending.text, refined: trimmed)
            final.text = choice.text
            if !choice.usedRefined {
                AppLogger.shared.log(.debug, .transcription, "refinement rejected by guard")
            }
        } catch {
            AppLogger.shared.log(.warning, .transcription, "refinement failed: \(error.localizedDescription)")
        }
    }
}
