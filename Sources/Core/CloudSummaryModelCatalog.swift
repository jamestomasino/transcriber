import Foundation

public enum CloudSummaryProvider: Equatable, Sendable {
    case openAI
    case anthropic

    public init?(backend: SummaryBackend) {
        switch backend {
        case .openai: self = .openAI
        case .anthropic: self = .anthropic
        default: return nil
        }
    }

    public var name: String {
        switch self {
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        }
    }
}

public struct CloudSummaryModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let retiring: Bool
    public let retirementDate: String?
}

/// Check the catalog with the user's provider key. The requests contain only
/// authentication and pagination, independent of meeting processing.
public struct CloudSummaryModelCatalog: Sendable {
    private let http: any HTTPClient

    public init(http: any HTTPClient) { self.http = http }

    public func list(provider: CloudSummaryProvider, apiKey: String) async throws -> [CloudSummaryModel] {
        switch provider {
        case .openAI: return try await openAI(apiKey: apiKey)
        case .anthropic: return try await anthropic(apiKey: apiKey)
        }
    }

    private func openAI(apiKey: String) async throws -> [CloudSummaryModel] {
        struct Page: Decodable {
            struct Model: Decodable {
                let id: String
                let created: Int?
                let shutdownDate: String?
            }
            let data: [Model]
        }
        let request = HTTPRequest(url: URL(string: "https://api.openai.com/v1/models")!, method: "GET",
                                  headers: ["Authorization": "Bearer \(apiKey)"])
        let page = try await response(Page.self, for: request)
        let eligible = page.data.filter { Self.isOpenAITextModel($0.id) }.sorted { left, right in
            if (left.shutdownDate == nil) != (right.shutdownDate == nil) { return left.shutdownDate == nil }
            let leftDate = left.created ?? 0
            let rightDate = right.created ?? 0
            if leftDate != rightDate { return leftDate > rightDate }
            return left.id < right.id
        }
        var seen: Set<String> = []
        return eligible.filter { seen.insert($0.id).inserted }.map {
            CloudSummaryModel(id: $0.id, displayName: $0.id, retiring: $0.shutdownDate != nil, retirementDate: $0.shutdownDate)
        }
    }

    // The OpenAI catalog lacks endpoint metadata. Omit recognizable models
    // for other modalities, and leave manual entry available for custom IDs.
    private static func isOpenAITextModel(_ id: String) -> Bool {
        let name = id.split(separator: ":").dropFirst(id.hasPrefix("ft:") ? 1 : 0).first.map(String.init) ?? id
        let textFamily = name.hasPrefix("gpt-") || name.hasPrefix("chatgpt-")
            || name.range(of: #"^o[0-9]+(?:$|-)"#, options: .regularExpression) != nil
        let incompatible = ["realtime", "audio", "image", "embedding", "transcrib", "transcription",
                            "tts", "whisper", "moderation", "search", "instruct", "deep-research"]
        return textFamily && !incompatible.contains(where: { name.contains($0) })
    }

    private func anthropic(apiKey: String) async throws -> [CloudSummaryModel] {
        struct Page: Decodable {
            struct Model: Decodable {
                let id: String
                let displayName: String?
                let lifecycle: String?
                let retiresAt: String?
            }
            let data: [Model]
            let hasMore: Bool
            let lastId: String?
        }
        let endpoint = URL(string: "https://api.anthropic.com/v1/models")!
        let headers = ["x-api-key": apiKey, "anthropic-version": "2026-10-21"]
        var active: [CloudSummaryModel] = []
        var retiring: [CloudSummaryModel] = []
        var seenIDs: Set<String> = []
        var seenCursors: Set<String> = []
        var cursor: String?

        for _ in 0..<20 {
            try Task.checkCancellation()
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "limit", value: "100")]
            if let cursor { components.queryItems?.append(URLQueryItem(name: "after_id", value: cursor)) }
            let request = HTTPRequest(url: components.url!, method: "GET", headers: headers)
            let page = try await response(Page.self, for: request)
            for model in page.data where !model.id.isEmpty && model.lifecycle != "retired" {
                guard seenIDs.insert(model.id).inserted else { continue }
                let entry = CloudSummaryModel(id: model.id, displayName: model.displayName ?? model.id,
                                              retiring: model.lifecycle == "deprecated" || model.retiresAt != nil,
                                              retirementDate: model.retiresAt)
                if entry.retiring { retiring.append(entry) } else { active.append(entry) }
            }
            if !page.hasMore { return active + retiring }
            guard let next = page.lastId, !next.isEmpty, seenCursors.insert(next).inserted else {
                throw HTTPError.decoding("The model catalog returned an invalid next page.")
            }
            cursor = next
        }
        throw HTTPError.decoding("The model catalog exceeded the maximum page count.")
    }

    private func response<T: Decodable>(_ type: T.Type, for request: HTTPRequest) async throws -> T {
        let response = try await http.send(request)
        guard (200..<300).contains(response.statusCode) else { throw HTTPError.badStatus(response.statusCode) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: response.body)
    }
}
