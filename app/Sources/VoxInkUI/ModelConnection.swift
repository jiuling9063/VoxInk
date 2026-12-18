import Foundation
import Security
import VoxInkCore

public enum ModelServicePurpose: String, Codable, CaseIterable, Sendable {
    case transcription, polishing

    var title: String { self == .transcription ? L("语音识别") : L("文字润色") }
}

public enum TranscriptionProtocol: String, Codable, CaseIterable, Sendable {
    case multipart, responses, chat, qwenASR

    var endpoint: String {
        switch self {
        case .multipart: "audio/transcriptions"
        case .responses: "responses"
        case .chat, .qwenASR: "chat/completions"
        }
    }

    var title: String {
        switch self {
        case .multipart: "Audio Transcriptions"
        case .responses: "Responses API · audio_url"
        case .chat: "Chat Completions · input_audio"
        case .qwenASR: "Qwen-ASR · Data URI"
        }
    }
}

public enum PolishingProtocol: String, Codable, Sendable {
    case openai, volcengine
}

public struct ModelConnection: Identifiable, Codable, Equatable, Sendable {
    public var id = UUID()
    public var name = ""
    public var purpose: ModelServicePurpose = .polishing
    // A missing value always means the original file upload, even for a newly supported host.
    public var transcriptionProtocol: TranscriptionProtocol?
    // Connections saved before Responses support use the original chat endpoint.
    public var polishingProtocol: PolishingProtocol?
    public var baseURL = ""
    public var model = ""
    public var timeoutSeconds: Double = 30
    public var extraBodyJSON = "{}"

    public init() {}

    var audioProtocol: TranscriptionProtocol { transcriptionProtocol ?? .multipart }

    var endpoint: String {
        switch purpose {
        case .transcription: audioProtocol.endpoint
        case .polishing: polishingProtocol == .volcengine ? "responses" : "chat/completions"
        }
    }

    func endpointURL() throws -> URL {
        guard let components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.scheme == "https" || (components.scheme == "http" && Self.allowsHTTP(host)),
              let url = components.url else { throw CloudServiceError.invalidURL }
        // Accept a base URL including its API version, or the complete endpoint.
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path == endpoint || path.hasSuffix("/" + endpoint) { return url }
        return url.appendingPathComponent(endpoint)
    }

    static func allowsHTTP(_ host: String) -> Bool {
        let name = host.lowercased()
        if ["localhost", "127.0.0.1", "[::1]", "::1"].contains(name) { return true }
        if name.hasSuffix(".local") && name.count > 6 { return true }
        let parts = name.components(separatedBy: ".")
        guard parts.count == 4 else { return false }
        let bytes = parts.compactMap(UInt8.init)
        guard bytes.count == 4, bytes.map(String.init) == parts else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
    }

    func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !model.contains("\r"), !model.contains("\n"),
              timeoutSeconds.isFinite, (1...120).contains(timeoutSeconds) else { throw CloudServiceError.invalidConfiguration }
        _ = try endpointURL()
        _ = try extraBody()
    }

    func extraBody() throws -> [String: Any] {
        // Literal NULs are invalid JSON and can make Foundation infer UTF-16 or UTF-32.
        guard let data = extraBodyJSON.data(using: .utf8), !data.contains(0),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              try Self.validateAndCountFields(value) == Self.rawFieldCount(in: data) else {
            throw CloudServiceError.invalidParameters
        }
        // Both purposes persist the raw JSON, even though only polishing sends it.
        guard purpose == .polishing else { return [:] }
        guard Set(value.keys).isDisjoint(with: ["model", "messages", "stream", "n", "tools", "tool_choice"]) else {
            throw CloudServiceError.invalidParameters
        }
        return value
    }

    private static let credentialFields: Set<String> = [
        "authorization", "proxyauthorization", "password", "clientsecret",
        "secretkey", "apitoken", "authtoken", "xauthtoken", "accesstoken", "refreshtoken", "bearertoken"
    ]

    // In valid JSON each colon outside a string marks one field. Foundation merging
    // duplicate keys (including escaped spellings) can only reduce that count.
    private static func rawFieldCount(in data: Data) -> Int {
        var bytes = data.makeIterator()
        var inString = false
        var count = 0
        while let byte = bytes.next() {
            switch byte {
            case UInt8(ascii: "\\"): _ = bytes.next()
            case UInt8(ascii: "\""): inString.toggle()
            case UInt8(ascii: ":") where !inString: count += 1
            default: break
            }
        }
        return count
    }

    private static func validateAndCountFields(_ value: Any) throws -> Int {
        if let fields = value as? [String: Any] {
            var count = fields.count
            for (key, item) in fields {
                let name = key.lowercased().filter { $0 != "_" && $0 != "-" && !$0.isWhitespace }
                guard !name.hasSuffix("apikey"), !name.hasSuffix("apisecret"), !credentialFields.contains(name) else {
                    throw CloudServiceError.invalidParameters
                }
                count += try validateAndCountFields(item)
            }
            return count
        }
        if let items = value as? [Any] {
            return try items.reduce(0) { try $0 + validateAndCountFields($1) }
        }
        return 0
    }
}

public struct ModelServiceSettings: Codable, Equatable, Sendable {
    public var connections: [ModelConnection] = []
    public var transcriptionID: UUID?
    public var polishingID: UUID?

    public init() {}

    func selectedID(for purpose: ModelServicePurpose) -> UUID? {
        purpose == .transcription ? transcriptionID : polishingID
    }

    func connection(for purpose: ModelServicePurpose) throws -> ModelConnection? {
        guard let id = selectedID(for: purpose) else { return nil }
        guard let connection = connections.first(where: { $0.id == id && $0.purpose == purpose }) else {
            throw CloudServiceError.missingConnection
        }
        try connection.validate()
        return connection
    }
}

public enum ArkModelAccessError: String, Decodable, Sendable {
    case notActivated = "ModelNotOpen"
    case notFound = "InvalidEndpointOrModel.NotFound"
    case endpointRequired = "InvalidEndpointOrModel.ModelIDAccessDisabled"

    var explanation: String {
        switch self {
        case .notActivated: L("方舟账号尚未开通这个模型，请在方舟控制台的「开通管理」中开通。")
        case .notFound: L("方舟找不到此模型或接入点，或当前密钥无权访问。请核对 ID 和所属项目。")
        case .endpointRequired: L("该方舟账号需要使用推理接入点。请填写当前项目有权访问的 ep- 接入点 ID。")
        }
    }
}

public enum CloudServiceError: Error, LocalizedError, Equatable {
    case invalidURL, invalidConfiguration, invalidParameters, missingConnection, keychain
    case busy, connectionInUse, addressChanged, authentication, rateLimited, timeout, network
    case http(Int), invalidResponse, emptyResponse, audioTooLarge, audioUnreadable
    case arkModelAccess(Int, ArkModelAccessError)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: L("公网服务须使用 HTTPS。地址不能包含凭据、查询参数或片段。")
        case .invalidConfiguration: L("请填写连接名称、模型 ID，并将超时设为 1–120 秒。")
        case .invalidParameters: L("额外参数必须是 JSON 对象，不能覆盖模型、消息、流式、工具或认证字段。")
        case .missingConnection: L("所选服务不可用，请在“识别与润色”中重新选择。")
        case .keychain: L("无法访问钥匙串，请检查权限后重试。")
        case .busy: L("当前任务结束后才能修改连接。")
        case .connectionInUse: L("该连接正在使用，请先切换服务后删除或更改用途。")
        case .addressChanged: L("服务地址已更改，请重新填写密钥，或选择清除已存密钥。")
        case .authentication: L("认证失败，请检查 API Key 和模型访问权限。")
        case .rateLimited: L("服务限流或额度不足，请检查账户后重试。")
        case .timeout: L("服务请求超时，请重试或调整连接的超时设置。")
        case .network: L("无法连接模型服务，请检查网络和服务地址。")
        case .http(let code): L("模型服务返回 HTTP \(code)，请检查接口类型、模型 ID 和服务状态。")
        case .arkModelAccess(let status, let error): "\(error.explanation) (HTTP \(status) · \(error.rawValue))"
        case .invalidResponse: L("服务返回格式不兼容或内容不完整，请检查接口和模型。")
        case .emptyResponse: L("服务未返回有效文字。")
        case .audioTooLarge: L("音频文件超过 25 MB，请使用较短的录音。")
        case .audioUnreadable: L("无法读取音频文件。")
        }
    }
}

@MainActor public protocol ModelCredentialStorage {
    func read(_ id: UUID) throws -> String?
    func write(_ value: String?, for id: UUID) throws
}

@MainActor public struct KeychainModelCredentials: ModelCredentialStorage {
    public init() {}
    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.voxink.model-connections",
         kSecAttrAccount as String: id.uuidString]
    }

    public func read(_ id: UUID) throws -> String? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { throw CloudServiceError.keychain }
        return value
    }

    public func write(_ value: String?, for id: UUID) throws {
        let request = query(id)
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(request as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudServiceError.keychain }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insertion = request.merging(attributes) { _, new in new }
            insertion[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(insertion as CFDictionary, nil) == errSecSuccess else { throw CloudServiceError.keychain }
        } else if status != errSecSuccess { throw CloudServiceError.keychain }
    }
}
