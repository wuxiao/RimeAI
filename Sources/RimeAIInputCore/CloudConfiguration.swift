import Foundation

/// Supported cloud LLM wire protocols.
public enum RimeAICloudProviderType: String, CaseIterable, Codable, Sendable, Equatable {
    case gemini
    case openai
    case anthropic

    public var displayName: String {
        switch self {
        case .gemini:
            return "Google Gemini"
        case .openai:
            return "OpenAI 兼容"
        case .anthropic:
            return "Anthropic 兼容"
        }
    }

    public var defaultEndpoint: String {
        switch self {
        case .gemini:
            return "https://generativelanguage.googleapis.com"
        case .openai:
            return "https://api.openai.com/v1"
        case .anthropic:
            return "https://api.anthropic.com"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .gemini:
            return "gemini-3.5-flash-lite"
        case .openai:
            return "gpt-4o-mini"
        case .anthropic:
            return "claude-haiku-4-5"
        }
    }

    public var suggestedModelIDs: [String] {
        switch self {
        case .gemini:
            return [
                "gemini-3.5-flash-lite",
                "gemini-3.8-flash",
                "gemini-2.5-flash-lite",
                "gemini-2.5-flash",
            ]
        case .openai:
            return [
                "gpt-4o-mini",
                "glm-5.3-flash",
                "deepseek-chat",
                "qwen-turbo",
            ]
        case .anthropic:
            return [
                "claude-haiku-4-5",
                "claude-sonnet-4-5",
            ]
        }
    }
}

/// Platform-neutral cloud service identifiers shared by settings documents
/// and the macOS credential implementation. Credentials themselves remain in
/// `CloudCredentialStore.swift` and are never part of settings import/export.
public enum RimeAICloudConfiguration {
    public static let defaultProviderType: RimeAICloudProviderType = .gemini
    public static let provider = defaultProviderType.displayName
    public static let endpoint = URL(
        string: defaultProviderType.defaultEndpoint
    )!
    public static let rankingModelIDs = [
        "gemini-3.5-flash-lite",
        "gemini-3.8-flash",
        "gemini-2.5-flash-lite",
        "gemini-2.5-flash",
        "glm-5.3-flash",
        "gpt-4o-mini",
        "claude-haiku-4-5",
    ]
    public static let defaultRankingModelID = defaultProviderType.defaultModelID
    public static let embeddingModelID = "text-embedding-v4"
    public static let embeddingDimensions = 512
    public static let credentialKey = "RIMEAI_CLOUD_API_KEY"

    public static func isValidModelID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (48 ... 57).contains(v)
                || (65 ... 90).contains(v)
                || (97 ... 122).contains(v)
                || v == 45 || v == 46 || v == 47 || v == 58 || v == 95
        }
    }

    public static func isValidEndpoint(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1") {
            return true
        }
        return false
    }
}
