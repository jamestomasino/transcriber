import Foundation

public struct VoiceEmbedding: Codable, Equatable, Sendable {
    public let model: String
    private let vector: [Float]

    public init?(model: String, values: [Float]) {
        guard values.count == 192, values.allSatisfy(\.isFinite) else { return nil }
        let norm = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm.isFinite, norm > 0 else { return nil }
        self.model = model
        self.vector = values.map { $0 / norm }
    }

    public func similarity(to other: Self) -> Float? {
        guard model == other.model, vector.count == 192, other.vector.count == 192 else { return nil }
        let score = zip(vector, other.vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        return score.isFinite && abs(score) <= 1.001 ? min(1, max(-1, score)) : nil
    }
}

public struct VoiceEvidence: Equatable, Sendable {
    public let speaker: String
    public let clean: [VoiceEmbedding]
    public let tentative: VoiceEmbedding?

    public init(speaker: String, clean: [VoiceEmbedding], tentative: VoiceEmbedding? = nil) {
        self.speaker = speaker
        self.clean = Array(clean.prefix(3))
        self.tentative = tentative
    }
}

public struct VoiceAnalysis: Sendable {
    public let segments: [TranscriptSegment]
    public let evidence: [VoiceEvidence]
    public init(segments: [TranscriptSegment], evidence: [VoiceEvidence] = []) {
        self.segments = segments
        self.evidence = evidence
    }
}

public struct VoiceProfile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let number: Int
    var name: String?
    var samples: [VoiceProfileSample] = []
    var mergedInto: UUID?

    public var displayName: String { name ?? String(format: "Speaker Profile %03d", number) }
}

struct VoiceProfileSample: Codable, Equatable, Sendable {
    let meetingID: UUID
    let embedding: VoiceEmbedding
}

public struct MeetingSpeakerReference: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: Self { self }
    public let meetingID: UUID
    public let summaryRevision: UUID
    public let speakerID: Int

    public init(meetingID: UUID, summaryRevision: UUID, speakerID: Int) {
        self.meetingID = meetingID
        self.summaryRevision = summaryRevision
        self.speakerID = speakerID
    }
}

public struct SpeakerReview: Codable, Equatable, Identifiable, Sendable {
    public let id: MeetingSpeakerReference
    public let expiresAt: Date
    let excerptExpiry: Date
    public var suggestedProfileID: UUID?
    public var excerpts: [String]
    var clean: [VoiceEmbedding]

    public var canCreateProfile: Bool { !clean.isEmpty }
}

public struct VoiceProfileLibrary: Codable, Equatable, Sendable {
    public private(set) var profiles: [VoiceProfile] = []
    private var links: [MeetingSpeakerReference: UUID] = [:]
    private var previousLinks: [MeetingSpeakerReference: UUID?] = [:]
    private var reviews: [SpeakerReview] = []
    private var nextNumber = 1
    private static let maxProfiles = 1_000
    private static let maxReviews = 500
    private static let maxSamples = 5
    public init() {}

    public var availableProfiles: [VoiceProfile] { profiles.filter { $0.mergedInto == nil } }

    public func profile(_ id: UUID) -> VoiceProfile? {
        var next = id
        for _ in profiles {
            guard let profile = profiles.first(where: { $0.id == next }) else { return nil }
            if let merged = profile.mergedInto { next = merged } else { return profile }
        }
        return nil
    }

    public func linkedProfile(for reference: MeetingSpeakerReference) -> VoiceProfile? {
        links[reference].flatMap(profile)
    }

    public func names(for meeting: Meeting) -> [Int: String] {
        guard let references = meeting.summary?.speakerReferences else { return [:] }
        return references.labels.reduce(into: [:]) { result, entry in
            let key = MeetingSpeakerReference(meetingID: meeting.id, summaryRevision: references.revision, speakerID: entry.key)
            result[entry.key] = linkedProfile(for: key)?.displayName
        }
    }

    public func linkedMeetingCount(for id: UUID) -> Int {
        Set(links.compactMap { profile($0.value)?.id == id ? $0.key.meetingID : nil }).count
    }

    public func pendingReviews(for meeting: Meeting, now: Date = Date()) -> [SpeakerReview] {
        guard let revision = meeting.summary?.speakerReferences?.revision else { return [] }
        return reviews.compactMap { review in
            guard review.id.meetingID == meeting.id, review.id.summaryRevision == revision,
                  review.expiresAt > now else { return nil }
            var visible = review
            if review.excerptExpiry <= now { visible.excerpts = [] }
            if visible.suggestedProfileID == nil {
                visible.suggestedProfileID = bestMatch(visible.clean)
            }
            return visible
        }.sorted { $0.id.speakerID < $1.id.speakerID }
    }

    public func relatedMeetingCount(for review: SpeakerReview, now: Date = Date()) -> Int {
        guard let sample = review.clean.first, review.suggestedProfileID == nil else { return 0 }
        var meetings: Set<UUID> = []
        for other in reviews where other.expiresAt > now && other.id.meetingID != review.id.meetingID {
            if let first = other.clean.first, (sample.similarity(to: first) ?? 0) >= 0.8 {
                meetings.insert(other.id.meetingID)
            }
        }
        return meetings.count
    }

    public mutating func review(meetingID: UUID, summary: MeetingSummary,
                                evidence: [VoiceEvidence], segments: [TranscriptSegment],
                                storeExcerpts: Bool, now: Date = Date()) {
        guard let references = summary.speakerReferences else { return }
        prune(now: now)
        removeRevisions(of: meetingID, except: references.revision)
        for voice in evidence {
            guard let id = references.labels.first(where: { $0.value == voice.speaker })?.key else { continue }
            let key = MeetingSpeakerReference(meetingID: meetingID, summaryRevision: references.revision, speakerID: id)
            guard links[key] == nil, !reviews.contains(where: { $0.id == key }) else { continue }
            let probe = voice.clean.isEmpty ? voice.tentative.map { [$0] } ?? [] : voice.clean
            let suggested = bestMatch(probe)
            guard suggested != nil || !voice.clean.isEmpty else { continue }
            let excerpts = storeExcerpts ? segments.lazy
                .filter { $0.speakerReferenceID == id && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .prefix(3).map { String($0.text.prefix(180)) } : []
            reviews.append(SpeakerReview(id: key, expiresAt: now.addingTimeInterval(30 * 86_400),
                excerptExpiry: now.addingTimeInterval(7 * 86_400), suggestedProfileID: suggested,
                excerpts: excerpts, clean: voice.clean))
        }
        if reviews.count > Self.maxReviews { reviews.removeFirst(reviews.count - Self.maxReviews) }
    }

    /// Suggestion thresholds are deliberately separate from diarization and
    /// from any future calibrated gate for unattended cross-meeting links.
    private func bestMatch(_ probes: [VoiceEmbedding]) -> UUID? {
        guard !probes.isEmpty else { return nil }
        var scores: [UUID: Float] = [:]
        for candidate in profiles {
            guard let target = profile(candidate.id) else { continue }
            let perProbe = probes.compactMap { probe in
                candidate.samples.compactMap { probe.similarity(to: $0.embedding) }.max()
            }
            guard perProbe.count == probes.count else { continue }
            let score = perProbe.reduce(0, +) / Float(perProbe.count)
            scores[target.id] = max(scores[target.id] ?? -1, score)
        }
        let matches = scores.sorted { $0.value > $1.value }
        guard let best = matches.first, best.value >= 0.65,
              matches.count == 1 || best.value - matches[1].value >= 0.06 else { return nil }
        return best.key
    }

    @discardableResult
    public mutating func link(_ reference: MeetingSpeakerReference, to id: UUID, now: Date = Date()) -> Bool {
        guard let target = profile(id), let index = profiles.firstIndex(where: { $0.id == target.id }) else { return false }
        prune(now: now)
        // Keep the previous ID (including an alias) so undo restores the exact link.
        let previous = links[reference]
        if let previous, profile(previous)?.id != target.id {
            removeLearning(for: reference.meetingID, from: previous)
        }
        previousLinks[reference] = .some(previous)
        links[reference] = target.id
        if let candidate = reviews.first(where: { $0.id == reference }), !candidate.clean.isEmpty,
           !profiles[index].samples.contains(where: { $0.meetingID == reference.meetingID }) {
            let additions = candidate.clean.prefix(2).map { VoiceProfileSample(meetingID: reference.meetingID, embedding: $0) }
            profiles[index].samples = Array((profiles[index].samples + additions).suffix(Self.maxSamples))
        }
        dismiss(reference)
        return true
    }

    @discardableResult
    public mutating func createProfile(for reference: MeetingSpeakerReference, now: Date = Date()) -> Bool {
        prune(now: now)
        guard profiles.count < Self.maxProfiles,
              let review = reviews.first(where: { $0.id == reference }), review.canCreateProfile else { return false }
        let id = UUID()
        profiles.append(VoiceProfile(id: id, number: nextNumber))
        nextNumber += 1
        return link(reference, to: id, now: now)
    }

    public mutating func dismiss(_ reference: MeetingSpeakerReference) { reviews.removeAll { $0.id == reference } }

    public mutating func unlink(_ reference: MeetingSpeakerReference) {
        guard let former = links.removeValue(forKey: reference) else { return }
        previousLinks[reference] = .some(former)
        removeLearning(for: reference.meetingID, from: former)
    }

    private mutating func removeLearning(for meetingID: UUID, from id: UUID) {
        guard let target = profile(id)?.id else { return }
        let affected = profiles.indices.filter { profile(profiles[$0].id)?.id == target }
        for index in affected {
            profiles[index].samples.removeAll { $0.meetingID == meetingID }
        }
    }

    public func canUndoLink(_ reference: MeetingSpeakerReference) -> Bool { previousLinks.keys.contains(reference) }

    public mutating func undoLink(_ reference: MeetingSpeakerReference) {
        guard let previous = previousLinks.removeValue(forKey: reference) else { return }
        if let current = links[reference], current != previous {
            removeLearning(for: reference.meetingID, from: current)
        }
        links[reference] = previous.flatMap { profile($0) == nil ? nil : $0 }
    }

    public mutating func rename(_ id: UUID, to name: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id && $0.mergedInto == nil }) else { return }
        let cleaned = String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
        profiles[index].name = cleaned.isEmpty ? nil : cleaned
    }

    @discardableResult
    public mutating func merge(_ source: UUID, into target: UUID) -> Bool {
        guard source != target, availableProfiles.contains(where: { $0.id == target }),
              let index = profiles.firstIndex(where: { $0.id == source && $0.mergedInto == nil }) else { return false }
        profiles[index].mergedInto = target
        return true
    }

    public func mergedProfiles(into id: UUID) -> [VoiceProfile] { profiles.filter { $0.mergedInto == id } }

    public mutating func undoMerge(_ source: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == source }) else { return }
        profiles[index].mergedInto = nil
    }

    public mutating func deleteProfile(_ id: UUID) {
        let removed = Set(profiles.filter { profile($0.id)?.id == id }.map(\.id))
        profiles.removeAll { removed.contains($0.id) }
        links = links.filter { !removed.contains($0.value) }
        previousLinks = previousLinks.filter { key, previous in
            links[key] != nil && previous.map { !removed.contains($0) } != false
        }
        reviews.removeAll { $0.suggestedProfileID.map(removed.contains) == true }
    }

    public mutating func clearPendingReview() { reviews = [] }
    public mutating func clearExcerpts() {
        for index in reviews.indices { reviews[index].excerpts = [] }
    }

    public mutating func removeRevisions(of id: UUID, except revision: UUID? = nil) {
        func keep(_ key: MeetingSpeakerReference) -> Bool { key.meetingID != id || key.summaryRevision == revision }
        reviews.removeAll { !keep($0.id) }
        links = links.filter { keep($0.key) }
        previousLinks = previousLinks.filter { keep($0.key) }
    }

    public mutating func prune(now: Date = Date(), liveMeetings: Set<UUID>? = nil) {
        reviews.removeAll { $0.expiresAt <= now || liveMeetings?.contains($0.id.meetingID) == false }
        for index in reviews.indices where reviews[index].excerptExpiry <= now {
            reviews[index].excerpts = []
        }
        if let liveMeetings {
            links = links.filter { liveMeetings.contains($0.key.meetingID) }
            previousLinks = previousLinks.filter { liveMeetings.contains($0.key.meetingID) }
        }
    }
}
