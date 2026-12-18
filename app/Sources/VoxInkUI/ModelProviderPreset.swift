import Foundation
import VoxInkCore

/// Presets describe compatible endpoints, not account-specific model availability.
enum ModelProviderPreset: String, CaseIterable, Identifiable {
    case siliconFlow, openAI, deepSeek, dashScope, volcengine, zhipu, kimi, gemini, groq, openRouter, custom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .siliconFlow: L("硅基流动")
        case .openAI: "OpenAI"
        case .deepSeek: "DeepSeek"
        case .dashScope: L("阿里云百炼")
        case .volcengine: L("火山方舟")
        case .zhipu: L("智谱")
        case .kimi: "Kimi"
        case .gemini: "Google Gemini"
        case .groq: "Groq"
        case .openRouter: "OpenRouter"
        case .custom: L("自定义接口")
        }
    }

    var baseURL: String {
        switch self {
        case .siliconFlow: "https://api.siliconflow.cn/v1"
        case .openAI: "https://api.openai.com/v1"
        case .deepSeek: "https://api.deepseek.com"
        case .dashScope: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .volcengine: "https://ark.cn-beijing.volces.com/api/v3"
        case .zhipu: "https://open.bigmodel.cn/api/paas/v4"
        case .kimi: "https://api.moonshot.cn/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .groq: "https://api.groq.com/openai/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .custom: ""
        }
    }

    var consoleURL: URL? {
        let address: String
        switch self {
        case .siliconFlow: address = "https://cloud.siliconflow.cn/me/account/ak"
        case .openAI: address = "https://platform.openai.com/api-keys"
        case .deepSeek: address = "https://platform.deepseek.com"
        case .dashScope: address = "https://bailian.console.aliyun.com"
        case .volcengine: address = "https://ark.volcengine.com/region:cn-beijing/apikey"
        case .zhipu: address = "https://bigmodel.cn"
        case .kimi: address = "https://platform.kimi.com"
        case .gemini: address = "https://aistudio.google.com/apikey"
        case .groq: address = "https://console.groq.com/keys"
        case .openRouter: address = "https://openrouter.ai/settings/keys"
        case .custom: return nil
        }
        return URL(string: address)
    }

    var documentationURL: URL? {
        let address: String
        switch self {
        case .siliconFlow: address = "https://docs.siliconflow.cn/docs/api/chat-completions-post"
        case .openAI: address = "https://developers.openai.com/api/docs"
        case .deepSeek: address = "https://api-docs.deepseek.com"
        case .dashScope: address = "https://help.aliyun.com/zh/model-studio/compatibility-of-openai-with-dashscope"
        case .volcengine: address = "https://docs.volcengine.com/docs/ark/quick-start?lang=zh"
        case .zhipu: address = "https://docs.bigmodel.cn/cn/guide/develop/openai/introduction"
        case .kimi: address = "https://platform.kimi.com/docs/get-api-key"
        case .gemini: address = "https://ai.google.dev/gemini-api/docs/openai"
        case .groq: address = "https://console.groq.com/docs"
        case .openRouter: address = "https://openrouter.ai/docs/quickstart"
        case .custom: return nil
        }
        return URL(string: address)
    }

    func documentationURL(for purpose: ModelServicePurpose) -> URL? {
        guard purpose == .transcription else { return documentationURL }
        switch self {
        case .siliconFlow: return URL(string: "https://docs.siliconflow.cn/docs/api/audio-transcriptions-post")
        case .volcengine: return URL(string: "https://docs.volcengine.com/docs/ark/audio-understanding?lang=zh")
        case .gemini: return URL(string: "https://ai.google.dev/gemini-api/docs/openai#audio-understanding")
        case .dashScope: return URL(string: "https://help.aliyun.com/zh/model-studio/qwen-asr-api-reference")
        case .openRouter: return URL(string: "https://openrouter.ai/docs/guides/overview/multimodal/audio")
        case .openAI: return URL(string: "https://developers.openai.com/api/docs/guides/speech-to-text")
        case .groq: return URL(string: "https://console.groq.com/docs/speech-to-text")
        default: return documentationURL
        }
    }

    private var defaultAudioProtocol: TranscriptionProtocol? {
        switch self {
        case .siliconFlow, .openAI, .groq, .custom: .multipart
        case .volcengine, .openRouter: .responses
        case .gemini: .chat
        case .dashScope: .qwenASR
        default: nil
        }
    }

    func supports(_ purpose: ModelServicePurpose) -> Bool {
        purpose == .polishing || defaultAudioProtocol != nil
    }

    static func available(for purpose: ModelServicePurpose) -> [Self] {
        allCases.filter { $0.supports(purpose) }
    }

    func model(for purpose: ModelServicePurpose) -> String {
        defaultModel(for: purpose)?.id ?? ""
    }

    func modelTitle(for id: String, purpose: ModelServicePurpose) -> String? {
        guard let model = defaultModel(for: purpose), model.id == id else { return nil }
        return model.title
    }

    private func defaultModel(for purpose: ModelServicePurpose) -> (id: String, title: String)? {
        if purpose == .transcription {
            switch self {
            case .siliconFlow: return ("Qwen/Qwen3-ASR-1.7B", "Qwen3 ASR 1.7B")
            case .openAI: return ("gpt-4o-mini-transcribe", "GPT-4o mini Transcribe")
            case .volcengine: return ("doubao-seed-2-2-turbo-261215", L("豆包 Seed 2.2 Turbo"))
            case .dashScope: return ("qwen3-asr-flash", "Qwen3 ASR Flash")
            case .gemini: return ("gemini-4-hydrogen", "Gemini 4 Hydrogen")
            case .groq: return ("whisper-large-v3-turbo", "Whisper Large v3 Turbo")
            default: return nil
            }
        }
        switch self {
        case .siliconFlow: return ("Qwen/Qwen3.5-122B-A10B", "Qwen3.5 122B-A10B")
        case .openAI: return ("gpt-4.1-mini", "GPT-4.1 mini")
        case .deepSeek: return ("deepseek-flash", "DeepSeek Flash")
        case .dashScope: return ("qwen-plus", "Qwen Plus")
        case .zhipu: return ("glm-5.3", "GLM-5.3")
        case .kimi: return ("kimi-k3", "Kimi K3")
        case .gemini: return ("gemini-3.8-flash", "Gemini 3.8 Flash")
        case .volcengine: return ("doubao-seed-2-1-lite-260915", L("豆包 Seed 2.1 Lite"))
        // These catalogs or deployments vary by account; let the user choose a model.
        case .groq, .openRouter, .custom: return nil
        }
    }

    func parameters(for purpose: ModelServicePurpose) -> String {
        guard purpose == .polishing else { return "{}" }
        switch self {
        case .siliconFlow: return #"{"enable_thinking":false,"temperature":0.2}"#
        case .deepSeek: return #"{"thinking":{"type":"disabled"}}"#
        case .kimi, .gemini: return #"{"reasoning_effort":"low"}"#
        default: return "{}"
        }
    }

    func makeConnection(for purpose: ModelServicePurpose) -> ModelConnection {
        var connection = ModelConnection()
        connection.purpose = purpose
        guard supports(purpose), self != .custom else { return connection }
        connection.name = "\(title) · \(purpose.title)"
        connection.baseURL = baseURL
        connection.model = model(for: purpose)
        connection.extraBodyJSON = parameters(for: purpose)
        if purpose == .transcription {
            connection.transcriptionProtocol = defaultAudioProtocol
        } else if self == .volcengine {
            connection.polishingProtocol = .volcengine
        }
        return connection
    }

    static func matching(_ connection: ModelConnection) -> Self {
        guard let endpoint = try? connection.endpointURL() else { return .custom }
        return available(for: connection.purpose).first { provider in
            guard provider != .custom else { return false }
            var preset = provider.makeConnection(for: connection.purpose)
            if connection.purpose == .transcription {
                guard preset.audioProtocol == connection.audioProtocol else { return false }
            } else if provider == .volcengine {
                preset.polishingProtocol = connection.polishingProtocol
            }
            return (try? preset.endpointURL()) == endpoint
        } ?? .custom
    }
}

extension ModelConnection {
    func sharesCredentialEndpoint(with other: Self) throws -> Bool {
        if try endpointURL() == other.endpointURL() { return true }
        // Ark accepts the same inference key at both official endpoints.
        return ModelProviderPreset.matching(self) == .volcengine && ModelProviderPreset.matching(other) == .volcengine
    }
}

extension ModelServiceSettings {
    struct ProviderOption: Identifiable {
        let provider: ModelProviderPreset
        let connection: ModelConnection?
        let title: String
        var id: String { connection?.id.uuidString ?? provider.rawValue }
    }

    func providerOptions(for purpose: ModelServicePurpose) -> [ProviderOption] {
        let saved = Dictionary(grouping: connections.filter { $0.purpose == purpose },
                               by: ModelProviderPreset.matching)
        return ModelProviderPreset.available(for: purpose).flatMap { provider in
            let accounts = saved[provider] ?? []
            var options = accounts.map { connection in
                ProviderOption(provider: provider, connection: connection,
                               title: provider == .custom || accounts.count > 1 ? connection.name : provider.title)
            }
            if accounts.isEmpty || provider == .custom {
                options.append(ProviderOption(provider: provider, connection: nil, title: provider == .custom ? provider.title + "…" : provider.title))
            }
            return options
        }
    }

    func credentialSource(for connection: ModelConnection) -> ModelConnection? {
        let provider = ModelProviderPreset.matching(connection)
        guard provider != .custom else { return nil }
        let candidates = connections.filter {
            $0.id != connection.id && $0.purpose != connection.purpose
                && ModelProviderPreset.matching($0) == provider
        }
        return candidates.first { selectedID(for: $0.purpose) == $0.id } ?? candidates.first
    }
}

struct ModelConnectionDraft {
    var connection: ModelConnection
    private(set) var provider: ModelProviderPreset
    var apiKey = ""
    var clearKey = false
    let original: ModelConnection?

    init(connection: ModelConnection, isExisting: Bool) {
        self.connection = connection
        provider = .matching(connection)
        original = isExisting ? connection : nil
    }

    mutating func selectProvider(_ provider: ModelProviderPreset) {
        guard provider != self.provider, provider.supports(connection.purpose) else { return }
        let previous = self.provider
        self.provider = provider
        let preset = provider.makeConnection(for: connection.purpose)
        connection.transcriptionProtocol = preset.transcriptionProtocol
        connection.polishingProtocol = preset.polishingProtocol
        guard provider != .custom else { return }
        if connection.name.isEmpty || connection.name == previous.makeConnection(for: connection.purpose).name {
            connection.name = preset.name
        }
        connection.baseURL = preset.baseURL
        connection.model = preset.model
        connection.extraBodyJSON = preset.extraBodyJSON
        // An unsaved key must never follow the user to a different provider.
        apiKey = ""
        clearKey = false
    }

    mutating func selectPurpose(_ purpose: ModelServicePurpose) {
        guard purpose != connection.purpose else { return }
        let previousName = provider.makeConnection(for: connection.purpose).name
        connection.purpose = purpose
        if !provider.supports(purpose) {
            provider = .custom
            connection.baseURL = ""
            if connection.name == previousName { connection.name = "" }
        }
        let preset = provider.makeConnection(for: purpose)
        connection.transcriptionProtocol = preset.transcriptionProtocol
        connection.polishingProtocol = preset.polishingProtocol
        if provider != .custom {
            connection.baseURL = preset.baseURL
            connection.model = preset.model
            connection.extraBodyJSON = preset.extraBodyJSON
            if connection.name == previousName { connection.name = preset.name }
        } else {
            connection.model = ""
            connection.extraBodyJSON = "{}"
        }
        apiKey = ""
        clearKey = false
    }

    mutating func updateModel(_ model: String) {
        if model != connection.model,
           connection.model == provider.model(for: connection.purpose),
           connection.extraBodyJSON == provider.parameters(for: connection.purpose) {
            connection.extraBodyJSON = "{}"
        }
        connection.model = model
    }

    mutating func selectTranscriptionProtocol(_ value: TranscriptionProtocol) {
        guard connection.purpose == .transcription, value != connection.audioProtocol else { return }
        removeExplicitEndpoint()
        connection.transcriptionProtocol = value
    }

    mutating func selectPolishingProtocol(_ value: PolishingProtocol) {
        guard connection.purpose == .polishing, value != (connection.polishingProtocol ?? .openai) else { return }
        removeExplicitEndpoint()
        connection.polishingProtocol = value
    }

    // A full endpoint pasted in the address field must not become "/responses/chat/completions".
    private mutating func removeExplicitEndpoint() {
        guard let url = URL(string: connection.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.path.hasSuffix("/" + connection.endpoint), var base = try? connection.endpointURL() else { return }
        for _ in connection.endpoint.split(separator: "/") { base.deleteLastPathComponent() }
        connection.baseURL = base.absoluteString
    }

    var endpointChanged: Bool {
        guard let original else { return false }
        return (try? original.sharesCredentialEndpoint(with: connection)) != true
    }

    var needsKey: Bool {
        provider != .custom && !clearKey && (original == nil || endpointChanged)
            && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSave: Bool { (try? connection.validate()) != nil && !needsKey }
}
