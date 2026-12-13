import Foundation

/// A typed reference inside saved summary text. The ID belongs to this summary's
/// meeting, so profile edits never rewrite the words surrounding a reference.
public enum SpeakerTextPart: Codable, Equatable, Sendable {
    case text(String)
    case speaker(Int)
}

public struct SummarySpeakerReferences: Codable, Equatable, Sendable {
    public let revision: UUID
    public let labels: [Int: String]
    let overall: [SpeakerTextPart]
    let keyPoints: [[SpeakerTextPart]]
    let decisions: [[SpeakerTextPart]]
    let actionItems: [[SpeakerTextPart]]

    static let markers = try! NSRegularExpression(pattern: #"\[\[voice:([^\]\r\n]{1,30})\]\]"#)

    static func marker(_ id: Int) -> String { "[[voice:\(id)]]" }

    static func ids(in text: String) -> Set<Int> {
        Set(markers.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
        })
    }

    static func parts(_ text: String, allowed: Set<Int>) -> [SpeakerTextPart] {
        var parts: [SpeakerTextPart] = []
        var cursor = text.startIndex
        for match in markers.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let full = Range(match.range, in: text), let value = Range(match.range(at: 1), in: text) else { continue }
            if full.lowerBound > cursor { parts.append(.text(String(text[cursor..<full.lowerBound]))) }
            if let id = Int(text[value]), allowed.contains(id) {
                parts.append(.speaker(id))
            } else {
                parts.append(.text("a speaker"))
            }
            cursor = full.upperBound
        }
        if cursor < text.endIndex { parts.append(.text(String(text[cursor...]))) }
        return parts
    }

    func render(_ parts: [SpeakerTextPart], names: [Int: String]) -> String {
        parts.map { part in
            switch part {
            case .text(let text): return text
            case .speaker(let id): return names[id] ?? labels[id] ?? "a speaker"
            }
        }.joined()
    }
}

extension Summary {
    /// Speaker labels are presentation data. Assign a local ID before handing
    /// text to a provider, and pass only meeting IDs, never names from profiles.
    static func identifySpeakers(in segments: [TranscriptSegment]) -> [TranscriptSegment] {
        var ids: [String: Int] = [:]
        return segments.map {
            var segment = $0
            guard !segment.speaker.isEmpty, segment.speaker != SpeakerAlignment.unknownSpeaker else {
                segment.speakerReferenceID = nil
                return segment
            }
            if ids[segment.speaker] == nil { ids[segment.speaker] = ids.count + 1 }
            segment.speakerReferenceID = ids[segment.speaker]
            return segment
        }
    }

    /// Section responses may carry only references present in their own input.
    /// The reduction may reuse references from its validated section digest.
    public static func validatedSpeakerMarkers(_ summary: MeetingSummary, transcript: String) -> MeetingSummary {
        let allowed = SummarySpeakerReferences.ids(in: transcript)
        func validate(_ text: String) -> String {
            SummarySpeakerReferences.parts(text, allowed: allowed).map {
                switch $0 {
                case .text(let text): return text
                case .speaker(let id): return SummarySpeakerReferences.marker(id)
                }
            }.joined()
        }
        var result = summary
        result.overall = validate(summary.overall)
        result.keyPoints = summary.keyPoints.map(validate)
        result.decisions = summary.decisions.map(validate)
        result.actionItems = summary.actionItems.map(validate)
        return result
    }

    public static func speakerInstructions(for transcript: String) -> String {
        guard !SummarySpeakerReferences.ids(in: transcript).isEmpty else { return "" }
        return """
        Speaker references look like [[voice:1]]. When attributing words or an explicit
        commitment to that speaker, reuse the exact reference from the evidence.
        Do not infer who a speaker is from an addressed or mentioned name. Preserve
        literal names of people mentioned or assigned work by others. Use generic
        wording if attribution is uncertain. Never invent speaker references.
        """
    }
}

extension MeetingSummary {
    mutating func saveSpeakerReferences(from segments: [TranscriptSegment]) {
        var labels: [Int: String] = [:]
        for segment in segments {
            if let id = segment.speakerReferenceID { labels[id] = segment.speaker }
        }
        let allowed = Set(labels.keys)
        let references = SummarySpeakerReferences(
            revision: UUID(), labels: labels,
            overall: SummarySpeakerReferences.parts(overall, allowed: allowed),
            keyPoints: keyPoints.map { SummarySpeakerReferences.parts($0, allowed: allowed) },
            decisions: decisions.map { SummarySpeakerReferences.parts($0, allowed: allowed) },
            actionItems: actionItems.map { SummarySpeakerReferences.parts($0, allowed: allowed) }
        )
        self = renderingSpeakers([:], references: references)
        if !labels.isEmpty { speakerReferences = references }
    }

    public func renderingSpeakers(_ names: [Int: String]) -> MeetingSummary {
        guard let speakerReferences else { return self }
        return renderingSpeakers(names, references: speakerReferences)
    }

    private func renderingSpeakers(_ names: [Int: String], references: SummarySpeakerReferences) -> MeetingSummary {
        var summary = self
        summary.overall = references.render(references.overall, names: names)
        summary.keyPoints = references.keyPoints.map { references.render($0, names: names) }
        summary.decisions = references.decisions.map { references.render($0, names: names) }
        summary.actionItems = references.actionItems.map { references.render($0, names: names) }
        return summary
    }
}
