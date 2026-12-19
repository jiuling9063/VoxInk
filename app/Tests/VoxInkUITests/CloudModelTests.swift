import AVFoundation
import Foundation
import Testing
import VoxInkCore
@testable import VoxInkUI

private func connection(_ purpose: ModelServicePurpose = .polishing, host: String = "models.example") -> ModelConnection {
    var value = ModelConnection()
    value.name = purpose.rawValue
    value.purpose = purpose
    value.baseURL = "https://\(host)/v1"
    value.model = "test-model"
    return value
}

private actor MockModelTransport: ModelHTTPTransport {
    var requests: [URLRequest] = []
    let status: Int
    let text: String
    let finish: String
    let delay: Duration
    let malformed: Bool
    let responseJSON: String?
    private(set) var cancelled = false

    init(status: Int = 200, text: String = "明天开会。", finish: String = "stop", delay: Duration = .zero, malformed: Bool = false,
         responseJSON: String? = nil) {
        self.status = status; self.text = text; self.finish = finish; self.delay = delay; self.malformed = malformed
        self.responseJSON = responseJSON
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        do { try await Task.sleep(for: delay) }
        catch { cancelled = true; throw error }
        let body: [String: Any] = request.url?.path.hasSuffix("audio/transcriptions") == true
            ? ["text": text]
            : ["choices": [["finish_reason": finish, "message": ["content": text]]]]
        let data: Data
        if let responseJSON {
            data = Data(responseJSON.utf8)
        } else {
            data = malformed ? Data("not-json".utf8) : try JSONSerialization.data(withJSONObject: body)
        }
        return (data,
                HTTPURLResponse(url: try #require(request.url), statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

@MainActor private final class MemoryModelCredentials: ModelCredentialStorage {
    var values: [UUID: String] = [:]
    var failWrites = false
    func read(_ id: UUID) throws -> String? { values[id] }
    func write(_ value: String?, for id: UUID) throws {
        if failWrites { throw CloudServiceError.keychain }
        values[id] = value
    }
}

private actor LocalFixtureTranscriber: TranscriptionService {
    private(set) var calls = 0
    private(set) var preparations = 0
    private(set) var steps: [String] = []
    func prepare() async throws { preparations += 1; steps.append("load") }
    private let silent: Bool
    init(silent: Bool = false) { self.silent = silent }
    func transcribe(url: URL) async throws -> String {
        calls += 1
        if silent { throw QwenTranscriptionService.ServiceError.noSpeech }
        return "明天开会"
    }
    func cancel() async { steps.append("release") }
}

private actor LocalFixturePolisher: PolishingService {
    private(set) var calls = 0
    func polish(_ text: String, model: PolishModel) async throws -> PolishResult {
        calls += 1
        return .init(accepted: true, reason: "fixture", text: "明天开会。")
    }
}

private func signalFixture() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000))
    buffer.frameLength = 8000
    buffer.floatChannelData?[0].initialize(repeating: 0.01, count: 8000)
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
    return url
}

struct CloudModelTests {
    @Test(arguments: [
        #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"partial"}]}]}"#,
        #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"refusal","text":"refused"}]}]}"#,
        #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"incomplete","content":[{"type":"output_text","text":"partial"}]}]}"#,
        #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"  "}]}]}"#
    ])
    func rejectsUnusableAudioResponsesWithoutRetry(json: String) async throws {
        let audio = try signalFixture()
        defer { try? FileManager.default.removeItem(at: audio) }
        let transport = MockModelTransport(responseJSON: json)
        let config = ModelProviderPreset.volcengine.makeConnection(for: .transcription)
        let client = CloudModelClient(connection: config, apiKey: nil, transport: transport)
        await #expect(throws: CloudServiceError.self) { try await client.transcribe(url: audio, language: .automatic) }
        #expect(await transport.requests.count == 1)
    }

    @MainActor @Test func arkBothPurposesReuseOnlyOfficialKeyAndRestoreIndependently() throws {
        let suite = "VoxInk.ArkAudio." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: preferences, modelCredentials: keys)
        var polish = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        polish.model = "existing-polish-model"
        try store.saveAndSelectModelConnection(polish, apiKey: "fixture")
        var speech = ModelProviderPreset.volcengine.makeConnection(for: .transcription)
        #expect(store.modelServices.credentialSource(for: speech)?.id == polish.id)
        try store.saveAndSelectModelConnection(speech, apiKey: nil, reuseKeyFrom: polish.id)
        #expect(try keys.read(speech.id) == "fixture")
        let saved = AppStore(preferences: preferences, modelCredentials: keys).modelServices
        #expect(try saved.connection(for: .transcription) == speech)
        #expect(try saved.connection(for: .polishing) == polish)
        speech.baseURL += "/another-tenant"
        #expect(saved.credentialSource(for: speech) == nil)
        #expect(throws: CloudServiceError.invalidConfiguration) {
            try store.saveAndSelectModelConnection(speech, apiKey: nil, reuseKeyFrom: polish.id)
        }
    }

    @Test func arkTranscribesInlineAudioWithNoFileRegistrationOrPartialOutput() async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let config = ModelProviderPreset.volcengine.makeConnection(for: .transcription)
        let reply = #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"skip"}]},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"  明天开会。 " }]}]}"#
        let transport = MockModelTransport(responseJSON: reply)
        let client = CloudModelClient(connection: config, apiKey: "fixture", transport: transport)
        #expect(try await client.transcribe(url: url, language: .cantonese) == "明天开会。")
        let requests = await transport.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://ark.cn-beijing.volces.com/api/v3/responses")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(request.httpBody)
        #expect(data.range(of: Data(#"\/"#.utf8)) == nil)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "doubao-seed-2-2-turbo-261215")
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == false)
        #expect((body["reasoning"] as? [String: String])?["effort"] == "none")
        let messages = try #require(body["input"] as? [[String: Any]])
        let parts = try #require(messages.last?["content"] as? [[String: String]])
        let audio = try #require(parts.first { $0["type"] == "input_audio" })
        let expected = try Data(contentsOf: url).base64EncodedString()
        #expect(audio["audio_url"] == "data:audio/wav;base64," + expected)
        #expect(parts.contains { $0["type"] == "input_text" && $0["text"]?.contains("yue") == true })
    }

    @Test(arguments: [ModelProviderPreset.gemini, .dashScope])
    func chatAndASRAudioFormatsStayDistinct(provider: ModelProviderPreset) async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        var config = provider.makeConnection(for: .transcription)
        config.model = "fixture"
        let transport = MockModelTransport()
        let client = CloudModelClient(connection: config, apiKey: nil, transport: transport)
        #expect(try await client.transcribe(url: url, language: .mandarin) == "明天开会。")
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == provider.baseURL + "/chat/completions")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let parts = try #require(messages.last?["content"] as? [[String: Any]])
        let audio = try #require(parts.first { $0["type"] as? String == "input_audio" }?["input_audio"] as? [String: String])
        let expected = try Data(contentsOf: url).base64EncodedString()
        if provider == .dashScope {
            #expect(parts.count == 1)
            #expect(audio == ["data": "data:audio/wav;base64," + expected])
            #expect((body["asr_options"] as? [String: String])?["language"] == "zh")
        } else {
            #expect(audio == ["format": "wav", "data": expected])
            #expect(parts.contains { $0["type"] as? String == "text" })
            #expect(body["asr_options"] == nil)
        }
    }

    @Test(arguments: [
        #"{"API_KEY":"fixture"}"#, #"{"Authorization":"fixture"}"#,
        #"{"options":{"apiKey":"fixture"}}"#, #"{"headers":{"X-API-Key":"fixture"}}"#,
        #"{"options":[null,[{"authorization":"fixture"}]]}"#, #"{"options":[{"api_key":"fixture"}]}"#,
        #"{"headers":{"Proxy-Authorization":"fixture"}}"#, #"{"provider":{"access_token":"fixture"}}"#
    ])
    func rejectsCredentialFieldsInExtraParameters(parameters: String) {
        var config = connection()
        config.extraBodyJSON = parameters
        #expect(throws: CloudServiceError.invalidParameters) { try config.validate() }
    }

    @MainActor @Test(arguments: [ModelServicePurpose.transcription, .polishing], [
        #"{"options":[{"api_secret":"fixture"}]}"#,
        #"{"headers":{"x-goog-api-key":"fixture"}}"#,
        #"{"headers":[{"X-Provider-API_\u004bEY":"fixture"}]}"#,
        #"{"headers":[{"aUtHoRiZaTiOn":"fixture"}]}"#,
        #"{"headers":{},"headers":{"Authorization":"fixture"}}"#,
        #"{"headers":{"Authorization":"fixture"},"headers":{}}"#,
        #"{"options":[{"limit":1,"lim\u0069t":2}]}"#
    ])
    func rejectsUnsafeParametersBeforeSavingEitherPurpose(purpose: ModelServicePurpose, parameters: String) throws {
        let suite = "VoxInk.UnsafeParameters." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: defaults, modelCredentials: keys)
        var config = connection(purpose)
        config.extraBodyJSON = parameters
        #expect(throws: CloudServiceError.invalidParameters) { try store.saveModelConnection(config, apiKey: "fixture") }
        #expect(store.modelServices.connections.isEmpty)
        #expect(defaults.data(forKey: "modelServices.v1") == nil)
        #expect(try keys.read(config.id) == nil)
    }

    @Test func rejectsDuplicateKeysHiddenByEncodingDetection() throws {
        // U+0122 contains a quote byte in UTF-16LE, but is not a JSON delimiter.
        let bytes = try #require(#"{"key":"Ģ","key":2}"#.data(using: .utf16LittleEndian))
        var config = connection()
        config.extraBodyJSON = String(decoding: bytes, as: UTF8.self)
        #expect(throws: CloudServiceError.invalidParameters) { try config.validate() }
    }

    @Test func allowsRepeatedValuesAndKeysInSeparateObjects() throws {
        var config = connection()
        config.extraBodyJSON = #"{"options":[{"label":"a\":b\\"},{"label":"a\":b\\"}],"separator":"\u0000"}"#
        let body = try config.extraBody()
        let options = try #require(body["options"] as? [[String: String]])
        #expect(options.map { $0["label"] } == ["a\":b\\", "a\":b\\"])
        #expect(body["separator"] as? String == "\0")
    }

    @Test func rejectsCredentialsBeforeSendingPolishRequest() async {
        let transport = MockModelTransport()
        var config = connection()
        config.extraBodyJSON = #"{"provider":[{"api-key":"fixture"}]}"#
        let client = CloudModelClient(connection: config, apiKey: nil, transport: transport)
        await #expect(throws: CloudServiceError.invalidParameters) { try await client.polish("明天开会", language: .mandarin) }
        #expect(await transport.requests.isEmpty)
    }

    @Test func allowsTokenLimitsAndNestedProviderOptions() throws {
        var config = connection()
        config.extraBodyJSON = #"{"max_tokens":512,"options":[{"model":"authorization","max_output_tokens":128}]}"#
        let body = try config.extraBody()
        #expect(body["max_tokens"] as? Int == 512)
        let options = try #require(body["options"] as? [[String: Any]])
        #expect(options.first?["max_output_tokens"] as? Int == 128)
        config.purpose = .transcription
        #expect(try config.extraBody().isEmpty)
    }
}

struct CloudModelClientTests {
    @Test(arguments: ["http://example.com/v1", "https://key@example.com/v1", "https://example.com/v1?key=x", "file:///tmp/models", "https://example.com/v1#fragment"])
    func rejectsUnsafeAddresses(address: String) {
        var value = connection(); value.baseURL = address
        #expect(throws: CloudServiceError.invalidURL) { try value.validate() }
    }

    @Test func supportsVersionedBasesFullEndpointsAndLocalServers() throws {
        var value = connection()
        #expect(try value.endpointURL().absoluteString == "https://models.example/v1/chat/completions")
        value.baseURL = "https://models.example/custom/v2/chat/completions"
        #expect(try value.endpointURL().absoluteString == value.baseURL)
        value.baseURL = "http://127.0.0.1:1234/v1/"
        #expect(try value.endpointURL().absoluteString == "http://127.0.0.1:1234/v1/chat/completions")
    }

    @Test func chatRequestKeepsUserTextAsDataAndSupportsProviderParameters() async throws {
        let transport = MockModelTransport()
        var config = connection(); config.extraBodyJSON = #"{"enable_thinking":false,"max_tokens":512}"#
        let client = CloudModelClient(connection: config, apiKey: "fixture-key", transport: transport)
        let result = try await client.polish("明天开会", language: .mandarin)
        #expect(result.accepted)
        #expect(result.text == "明天开会。")
        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
        let requestData = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
        #expect(body["stream"] as? Bool == false)
        #expect(body["enable_thinking"] as? Bool == false)
        #expect(body["max_tokens"] as? Int == 512)
        let messages = try #require(body["messages"] as? [[String: String]])
        let user = try JSONDecoder().decode([String: String].self, from: Data(try #require(messages.last?["content"]).utf8))
        #expect(user == ["source": "明天开会"])
    }

    @Test(arguments: [#"{"stream":true}"#, #"{"messages":[]}"#, #"{"model":"other"}"#, #"{"tools":[]}"#, "[]", "bad-json"])
    func rejectsOverrides(parameters: String) {
        var config = connection(); config.extraBodyJSON = parameters
        #expect(throws: CloudServiceError.invalidParameters) { try config.validate() }
    }

    @Test(arguments: ["completed", "incomplete"])
    func volcengineReadsOnlyAssistantOutputText(status: String) async throws {
        var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        ark.model = "endpoint-id"
        let details = status == "incomplete" ? #"{"reason":"max_output_tokens"}"# : "null"
        let transport = MockModelTransport(responseJSON: """
            {"status":"\(status)","incomplete_details":\(details),"output":[
                {"type":"reasoning","summary":[{"text":"内部推理"}]},
                {"type":"message","role":"assistant","content":[
                    {"type":"output_text","text":"明天"},{"type":"output_text","text":"开会。"}]}]}
            """)
        let result = try await CloudModelClient(connection: ark, apiKey: nil, transport: transport).polish("明天开会", language: .mandarin)
        #expect(result.accepted)
        #expect(result.text == "明天开会。")
        #expect(result.reason == (status == "incomplete" ? "length" : "checks_passed"))
        let request = try #require(await transport.requests.first)
        #expect(request.url?.path == "/api/v3/responses")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "endpoint-id")
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == false)
        let input = try #require(body["input"] as? [[String: String]])
        #expect(input.map { $0["role"] } == ["system", "user"])
        let source = try #require(input.last?["content"])
        #expect(try JSONDecoder().decode([String: String].self, from: Data(source.utf8)) == ["source": "明天开会"])
    }

    @Test(arguments: [
        #"{"status":"completed","output":[{"type":"reasoning","summary":[]}]}"#,
        #"{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[]}"#,
        #"{"status":"failed","output":[]}"#
    ])
    func volcengineRejectsResponsesWithoutUsableText(json: String) async {
        var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        ark.model = "endpoint-id"
        let client = CloudModelClient(connection: ark, apiKey: nil, transport: MockModelTransport(responseJSON: json))
        await #expect(throws: CloudServiceError.invalidResponse) { try await client.polish("明天开会", language: .mandarin) }
    }

    @Test func transcriptionMultipartContainsAudioModelAndLanguageWithoutLocalPath() async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = MockModelTransport(text: "会议开始。")
        let client = CloudModelClient(connection: connection(.transcription), apiKey: nil, transport: transport)
        #expect(try await client.transcribe(url: url, language: .mandarin) == "会议开始。")
        let request = try #require(await transport.requests.first)
        #expect(request.url?.path == "/v1/audio/transcriptions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let body = try #require(request.httpBody)
        #expect(body.range(of: try Data(contentsOf: url)) != nil)
        let prefix = String(decoding: body.prefix(1000), as: UTF8.self)
        #expect(prefix.contains("name=\"model\"\r\n\r\ntest-model"))
        #expect(prefix.contains("name=\"language\"\r\n\r\nzh"))
        #expect(prefix.contains("filename=\"audio.wav\""))
        #expect(!prefix.contains(url.path))
    }

    @Test(arguments: [ArkModelAccessError.notActivated, .notFound, .endpointRequired])
    func arkModelAccessFailuresOnlyExposeKnownCodes(code: ArkModelAccessError) async {
        var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        ark.model = "fixture"
        let transport = MockModelTransport(status: 404, responseJSON: """
        {"error":{"code":"\(code.rawValue)","message":"private-provider-body"}}
        """)
        let error = CloudServiceError.arkModelAccess(404, code)
        await #expect(throws: error) { try await CloudModelClient(connection: ark, apiKey: nil, transport: transport).polish("测试", language: .mandarin) }
        #expect(error.localizedDescription.contains(code.rawValue))
        #expect(!error.localizedDescription.contains("private-provider-body"))
        let foreign = CloudModelClient(connection: connection(), apiKey: nil, transport: transport)
        await #expect(throws: CloudServiceError.http(404)) { try await foreign.polish("测试", language: .mandarin) }
    }

    @Test func arkDictationSkipsThinkingOnlyForTheVerifiedModelAndRespectsExplicitParameters() async throws {
        let model = "doubao-seed-2-1-lite-260915"
        for (id, parameters, expected) in [
            (model, "{}", "disabled"), (model, #"{"thinking":{"type":"enabled"}}"#, "enabled"),
            (model, #"{"reasoning":{"effort":"high"}}"#, nil), ("ep-opaque", "{}", nil)
        ] {
            var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
            ark.model = id; ark.extraBodyJSON = parameters
            let transport = MockModelTransport(responseJSON: #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"明天开会。"}]}]}"#)
            _ = try await CloudModelClient(connection: ark, apiKey: nil, transport: transport).polish("明天开会", language: .mandarin)
            let data = try #require(await transport.requests.first?.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((body["thinking"] as? [String: String])?["type"] == expected)
        }
    }

    @Test func unknownArkErrorIsNotEchoed() async {
        var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        ark.model = "fixture"
        let client = CloudModelClient(connection: ark, apiKey: nil, transport: MockModelTransport(status: 404, responseJSON: #"{"error":{"code":"private-provider-body"}}"#))
        await #expect(throws: CloudServiceError.http(404)) { try await client.polish("测试", language: .mandarin) }
    }

    @Test func automaticLanguageDoesNotForceChinese() async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = MockModelTransport()
        _ = try await CloudModelClient(connection: connection(.transcription), apiKey: nil, transport: transport).transcribe(url: url, language: .automatic)
        let body = try #require(await transport.requests.first?.httpBody)
        #expect(!String(decoding: body.prefix(700), as: UTF8.self).contains("name=\"language\""))
    }

    @Test(arguments: [(401, CloudServiceError.authentication), (403, .authentication), (429, .rateLimited), (503, .http(503)), (302, .http(302))])
    func mapsHTTPFailuresWithoutEchoingResponse(status: Int, expected: CloudServiceError) async {
        let client = CloudModelClient(connection: connection(), apiKey: nil, transport: MockModelTransport(status: status, text: "private-provider-body"))
        await #expect(throws: expected) { try await client.polish("明天开会", language: .mandarin) }
        #expect(!expected.localizedDescription.contains("private-provider-body"))
    }

    @Test func localNetworkHTTPBoundaries() {
        for host in ["10.0.0.1", "172.16.0.0", "172.31.255.255", "192.168.4.3", "169.254.1.2", "mac.local"] {
            #expect(ModelConnection.allowsHTTP(host))
        }
        for host in ["172.15.255.255", "172.32.0.0", "192.169.0.1", "010.0.0.1", "10.0.0.256", "mac.local.example"] {
            #expect(!ModelConnection.allowsHTTP(host))
        }
    }

    @Test func truncatedResponseCarriesWarningAndStillRunsSafetyChecks() async throws {
        let client = CloudModelClient(connection: connection(), apiKey: nil, transport: MockModelTransport(finish: "length"))
        let result = try await client.polish("明天开会", language: .mandarin)
        #expect(result.reason == "length")
    }

    @Test func malformedOrUnsupportedResponseIsRejected() async {
        for transport in [MockModelTransport(malformed: true), MockModelTransport(finish: "content_filter")] {
            await #expect(throws: CloudServiceError.invalidResponse) {
                try await CloudModelClient(connection: connection(), apiKey: nil, transport: transport).polish("明天开会", language: .mandarin)
            }
        }
    }

    @Test func inventedAnswerIsRejectedAndSourcePreserved() async throws {
        let client = CloudModelClient(connection: connection(), apiKey: nil, transport: MockModelTransport(text: "法国首都是巴黎。"))
        let source = "请问法国首都是什么？"
        let result = try await client.polish(source, language: .mandarin)
        #expect(!result.accepted)
        #expect(result.text == source)
    }

    @Test func styleSelectsPromptAndValidationTogether() async throws {
        let source = "我们，嗯，明天讨论这个方案，下午三点。"
        let output = "我们明天下午三点讨论这个方案。"
        for style in PolishStyle.allCases {
            let transport = MockModelTransport(text: output)
            let client = CloudModelClient(connection: connection(), apiKey: nil, transport: transport)
            let result = try await client.polish(source, language: .mandarin, style: style)
            #expect(result.accepted == (style == .natural))
            #expect(result.text == (style == .natural ? output : source))
            let body = try #require(await transport.requests.first?.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let messages = try #require(json["messages"] as? [[String: String]])
            #expect(messages.first?["content"] == style.prompt(language: .mandarin))
        }
    }

    @Test func totalDeadlineCancelsTransport() async {
        var config = connection(); config.timeoutSeconds = 1
        let transport = MockModelTransport(delay: .seconds(30))
        await #expect(throws: CloudServiceError.timeout) {
            try await CloudModelClient(connection: config, apiKey: nil, transport: transport).polish("明天开会", language: .mandarin)
        }
        #expect(await transport.cancelled)
    }

    @Test func cancellationPropagatesToTransport() async throws {
        let transport = MockModelTransport(delay: .seconds(30))
        let task = Task { try await CloudModelClient(connection: connection(), apiKey: nil, transport: transport).polish("明天开会", language: .mandarin) }
        for _ in 0..<100 {
            if await !transport.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await transport.cancelled)
    }

    @Test func noSpeechNeverUploads() async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = MockModelTransport()
        let service = CloudTranscriptionService(client: .init(connection: connection(.transcription), apiKey: nil, transport: transport), speechDetector: { _ in false })
        await #expect(throws: QwenTranscriptionService.ServiceError.noSpeechDetected) { try await service.transcribe(url: url) }
        #expect(await transport.requests.isEmpty)
    }
}

@MainActor struct ModelConnectionSettingsTests {
    @Test(arguments: [ModelServicePurpose.transcription, .polishing])
    func inlineModelIDPersistsWithoutChangingConnectionOrCredentials(purpose: ModelServicePurpose) throws {
        let suite = "VoxInk.InlineModel." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: preferences, modelCredentials: keys)
        var original = connection(purpose)
        original.extraBodyJSON = purpose == .polishing ? #"{"max_tokens":512}"# : "{}"
        try store.saveAndSelectModelConnection(original, apiKey: "fixture-preserved")
        let before = store.modelServices
        keys.failWrites = true
        try store.updateModelID(original.id, model: "  provider/custom-model  ")
        var expected = before
        expected.connections[0].model = "provider/custom-model"
        #expect(store.modelServices == expected)
        #expect(try keys.read(original.id) == "fixture-preserved")
        #expect(AppStore(preferences: preferences, modelCredentials: keys).modelServices == expected)
    }

    @Test func invalidOrBusyInlineEditsLeaveStoredModelUntouched() throws {
        let store = AppStore(preferences: nil, modelCredentials: MemoryModelCredentials())
        let original = connection()
        try store.saveAndSelectModelConnection(original, apiKey: nil)
        let before = store.modelServices
        for invalid in ["", "   ", "provider/one\nother", "provider/one\rother"] {
            #expect(throws: CloudServiceError.invalidConfiguration) { try store.updateModelID(original.id, model: invalid) }
            #expect(store.modelServices == before)
        }
        #expect(throws: CloudServiceError.missingConnection) { try store.updateModelID(UUID(), model: "model") }
        store.configureShortcutRegistration { _ in true }
        #expect(store.beginShortcutRecording())
        #expect(throws: CloudServiceError.busy) { try store.updateModelID(original.id, model: "model") }
        #expect(store.modelServices == before)
        store.finishShortcutRecording()
    }

    @Test func stylePersistsWithoutChangingProviderAndCannotChangeWhileBusy() throws {
        let name = "VoxInk.PolishStyle." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        let store = AppStore(preferences: prefs, modelCredentials: MemoryModelCredentials())
        #expect(store.polishStyle == .original)
        let services = store.modelServices
        store.setPolishStyle(.natural)
        #expect(store.modelServices == services)
        #expect(AppStore(preferences: prefs).polishStyle == .natural)
        store.configureShortcutRegistration { _ in true }
        #expect(store.beginShortcutRecording())
        store.setPolishStyle(.original)
        #expect(store.polishStyle == .natural)
        store.finishShortcutRecording()
    }

    @Test func togglingPolishingRestoresSelectedProviderModelAndStyle() throws {
        let store = AppStore(preferences: nil, modelCredentials: MemoryModelCredentials())
        var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        ark.model = "saved-endpoint"
        try store.saveAndSelectModelConnection(ark, apiKey: "fixture-key")
        store.setPolishStyle(.natural)
        let services = store.modelServices

        store.setPolishingEnabled(false)
        #expect(!store.polishingEnabled)
        store.setPolishingEnabled(true)
        #expect(store.polishingEnabled)
        #expect(store.modelServices == services)
        #expect(store.modelServices.polishingID == ark.id)
        #expect(store.polishStyle == .natural)
    }

    @Test func saveAndUseReusesProviderKeyWithoutChangingOtherPurpose() throws {
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: nil, modelCredentials: keys)
        let speech = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        let polish = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        try store.saveAndSelectModelConnection(speech, apiKey: "fixture-shared-key")
        try store.saveAndSelectModelConnection(polish, apiKey: "", reuseKeyFrom: speech.id)
        #expect(store.modelServices.transcriptionID == speech.id)
        #expect(store.modelServices.polishingID == polish.id)
        #expect(store.polishingEnabled)
        #expect(try keys.read(polish.id) == "fixture-shared-key")
    }

    @Test func failedSaveAndUseKeepsOriginalSelectionAndCredentials() throws {
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: nil, modelCredentials: keys)
        let original = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        try store.saveAndSelectModelConnection(original, apiKey: "fixture-original")
        store.setPolishingEnabled(false)
        let next = ModelProviderPreset.openAI.makeConnection(for: .polishing)
        keys.failWrites = true
        #expect(throws: CloudServiceError.keychain) {
            try store.saveAndSelectModelConnection(next, apiKey: "fixture-new")
        }
        #expect(store.modelServices.polishingID == original.id)
        #expect(!store.polishingEnabled)
        #expect(store.modelServices.connections == [original])
        #expect(try keys.read(original.id) == "fixture-original")
    }

    @Test func keyReuseRejectsOtherProvidersAndChangedEndpoints() throws {
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: nil, modelCredentials: keys)
        let source = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        try store.saveAndSelectModelConnection(source, apiKey: "fixture-original")
        var changed = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        changed.baseURL = "https://api.siliconflow.cn.untrusted.example/v1"
        for target in [changed, ModelProviderPreset.openAI.makeConnection(for: .polishing)] {
            #expect(throws: CloudServiceError.invalidConfiguration) {
                try store.saveAndSelectModelConnection(target, apiKey: "", reuseKeyFrom: source.id)
            }
            #expect(try keys.read(target.id) == nil)
        }
        #expect(store.modelServices.polishingID == nil)
        #expect(store.modelServices.connections == [source])
    }

    @Test func missingSharedKeyDoesNotSaveOrActivateConnection() throws {
        let store = AppStore(preferences: nil, modelCredentials: MemoryModelCredentials())
        let speech = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        try store.saveModelConnection(speech, apiKey: nil)
        let polish = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        #expect(throws: CloudServiceError.keychain) {
            try store.saveAndSelectModelConnection(polish, apiKey: "", reuseKeyFrom: speech.id)
        }
        #expect(store.modelServices.polishingID == nil)
        #expect(store.modelServices.connections == [speech])
    }

    @Test func confirmedRemovalUsesLocalAndKeychainFailurePreservesSelection() throws {
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: nil, modelCredentials: keys)
        let polish = ModelProviderPreset.openAI.makeConnection(for: .polishing)
        try store.saveAndSelectModelConnection(polish, apiKey: "fixture")
        keys.failWrites = true
        #expect(throws: CloudServiceError.keychain) {
            try store.deleteModelConnection(polish.id, useLocalIfSelected: true)
        }
        #expect(store.modelServices.polishingID == polish.id)
        keys.failWrites = false
        try store.deleteModelConnection(polish.id, useLocalIfSelected: true)
        #expect(store.modelServices.polishingID == nil)
        #expect(store.modelServices.connections.isEmpty)
        #expect(try keys.read(polish.id) == nil)
    }

    @Test func persistsIndependentSelectionsWithoutCredentials() throws {
        let suite = "VoxInk.CloudTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = MemoryModelCredentials()
        let store = AppStore(preferences: defaults, modelCredentials: keys)
        let asr = connection(.transcription), polish = connection(.polishing)
        try store.saveModelConnection(asr, apiKey: "fixture-asr-key")
        try store.saveModelConnection(polish, apiKey: "fixture-polish-key")
        try store.selectModelService(asr.id, for: .transcription)
        try store.selectModelService(polish.id, for: .polishing)
        let restored = AppStore(preferences: defaults, modelCredentials: keys)
        #expect(restored.modelServices.transcriptionID == asr.id)
        #expect(restored.modelServices.polishingID == polish.id)
        let json = String(decoding: try #require(defaults.data(forKey: "modelServices.v1")), as: UTF8.self)
        #expect(!json.contains("fixture-asr-key"))
        #expect(!json.contains("fixture-polish-key"))
        #expect(try keys.read(asr.id) == "fixture-asr-key")
    }

    @Test func failedKeychainWriteDoesNotSaveConnection() {
        let keys = MemoryModelCredentials(); keys.failWrites = true
        let store = AppStore(preferences: nil, modelCredentials: keys)
        #expect(throws: CloudServiceError.keychain) { try store.saveModelConnection(connection(), apiKey: "fixture") }
        #expect(store.modelServices.connections.isEmpty)
    }

    @Test func editingAddressRequiresNewKeyOrExplicitRemoval() throws {
        let keys = MemoryModelCredentials(), store = AppStore(preferences: nil, modelCredentials: MemoryModelCredentials())
        var config = connection()
        try store.saveModelConnection(config, apiKey: "fixture")
        config.baseURL = "https://another.example/v1"
        #expect(throws: CloudServiceError.addressChanged) { try store.saveModelConnection(config, apiKey: nil) }
        try store.saveModelConnection(config, apiKey: nil, clearKey: true)
        #expect(store.modelServices.connections.first?.baseURL == config.baseURL)
        let other = AppStore(preferences: nil, modelCredentials: keys)
        try other.saveModelConnection(config, apiKey: "first")
        config.name = "renamed"
        try other.saveModelConnection(config, apiKey: nil)
        #expect(try keys.read(config.id) == "first")
        try other.deleteModelConnection(config.id)
        #expect(try keys.read(config.id) == nil)
    }

    @Test func protectsActiveConnectionsAndRejectsWrongPurpose() throws {
        let store = AppStore(preferences: nil, modelCredentials: MemoryModelCredentials())
        var config = connection(.transcription)
        try store.saveModelConnection(config, apiKey: nil)
        #expect(throws: CloudServiceError.missingConnection) { try store.selectModelService(config.id, for: .polishing) }
        try store.selectModelService(config.id, for: .transcription)
        #expect(throws: CloudServiceError.connectionInUse) { try store.deleteModelConnection(config.id) }
        config.purpose = .polishing
        #expect(throws: CloudServiceError.connectionInUse) { try store.saveModelConnection(config, apiKey: nil) }
    }

    @Test func cloudPreparationDoesNotLoadLocalModel() async throws {
        let local = LocalFixtureTranscriber()
        let store = AppStore(service: local, preferences: nil, modelCredentials: MemoryModelCredentials(), microphoneStatus: { .authorized })
        let config = connection(.transcription)
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .transcription)
        store.refreshPermissions()
        #expect(store.canRecord)
        #expect(store.modelState == .notLoaded)
        store.warmUp()
        store.installModel()
        #expect(await local.preparations == 0)
        await store.shutdown()
    }

    @Test func localTranscriptionAndCloudPolishingWorkWithoutLocalPolishModels() async throws {
        let transport = MockModelTransport(), local = LocalFixtureTranscriber(), keys = MemoryModelCredentials()
        let store = AppStore(polishDeviceProvider: { .init(memoryGB: 4, appleSilicon: false) }, polishInventory: { [] },
                             service: local, preferences: nil, modelCredentials: keys, modelTransport: transport, audioCleaner: { _ in })
        let config = connection()
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .polishing)
        store.setPolishingEnabled(true)
        await store.handlePolishMemoryPressure(2)
        await store.transcribePrepared(URL(fileURLWithPath: "/fixture.wav"))
        #expect(await local.calls == 1)
        #expect(await transport.requests.count == 1)
        #expect(store.rawTranscript == "明天开会")
        #expect(store.transcript == "明天开会。")
        await store.shutdown()
    }

    @Test func cloudTranscriptionAndLocalPolishingUseIndependentServices() async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = MockModelTransport(text: "明天开会"), local = LocalFixtureTranscriber(), polisher = LocalFixturePolisher()
        let store = AppStore(polishingService: polisher, polishDeviceProvider: { .init(memoryGB: 16) },
                             polishInventory: { [.balanced] }, service: local,
                             preferences: nil, modelCredentials: MemoryModelCredentials(), modelTransport: transport,
                             cloudSpeechDetector: { _ in true }, audioCleaner: { _ in })
        let config = connection(.transcription)
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .transcription)
        store.setPolishingEnabled(true)
        await store.transcribePrepared(url)
        #expect(await local.calls == 0)
        #expect(await polisher.calls == 1)
        #expect(await transport.requests.first?.url?.path == "/v1/audio/transcriptions")
        #expect(store.transcript == "明天开会。")
        #expect(store.modelState == .notLoaded)
        await store.shutdown()
    }

    @Test func cloudFailurePreservesUnpolishedText() async throws {
        let store = AppStore(service: LocalFixtureTranscriber(), preferences: nil, modelCredentials: MemoryModelCredentials(),
                             modelTransport: MockModelTransport(status: 429), audioCleaner: { _ in })
        let config = connection()
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .polishing)
        store.setPolishingEnabled(true)
        await store.transcribePrepared(URL(fileURLWithPath: "/fixture.wav"))
        #expect(store.transcript == "明天开会")
        #expect(store.phase == .ready)
        #expect(store.polishMessage.contains("限流"))
        let entry = try #require(store.sessionHistory.first)
        #expect(entry.polishDuration != nil)
        #expect(entry.pasteDuration == nil)
        await store.shutdown()
    }

    @Test(arguments: [false, true])
    func explicitLocalRetryUsesSavedAudioWithoutChangingCloudSelection(silent: Bool) async throws {
        let url = try signalFixture()
        let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let directory = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory); try? FileManager.default.removeItem(at: url) }
        let local = LocalFixtureTranscriber(silent: silent), transport = MockModelTransport(status: 401)
        let store = AppStore(service: local, preferences: nil, modelCredentials: MemoryModelCredentials(),
                             modelTransport: transport, cloudSpeechDetector: { _ in true }, audioCleaner: { _ in },
                             audioRecovery: AudioRecoveryStore(root: directory))
        store.warmUp()
        while !store.canStart { await Task.yield() }
        let config = connection(.transcription)
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .transcription)
        await store.transcribePrepared(url)
        try #require(store.retainedAudio != nil)
        #expect(store.localRetryAvailable)
        #expect(await local.calls == 0)
        store.retryRetainedAudio(useLocal: true)
        while !store.canStart { await Task.yield() }
        #expect(store.modelServices.transcriptionID == config.id)
        #expect(await local.calls == 1)
        #expect(await transport.requests.count == 1)
        try store.selectModelService(nil, for: .transcription)
        while !store.canStart { await Task.yield() }
        #expect(await local.steps == ["load", "release", "release", "load"])
        await store.shutdown()
    }

    @Test func cloudTranscriptionFailureDoesNotMarkLocalModelBrokenOrFallback() async throws {
        let url = try signalFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let local = LocalFixtureTranscriber()
        let store = AppStore(service: local, preferences: nil, modelCredentials: MemoryModelCredentials(), modelTransport: MockModelTransport(status: 401),
                             cloudSpeechDetector: { _ in true }, audioCleaner: { _ in })
        let config = connection(.transcription)
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .transcription)
        await store.transcribePrepared(url)
        #expect(store.phase == .failed)
        #expect(store.recovery == .configureService)
        #expect(store.modelState == .notLoaded)
        #expect(await local.calls == 0)
        #expect(store.sessionHistory.isEmpty)
        await store.shutdown()
    }

    @Test func staleConnectionCancellationCannotStopNextTest() async throws {
        let store = AppStore(service: LocalFixtureTranscriber(), preferences: nil,
                             modelCredentials: MemoryModelCredentials(), modelTransport: MockModelTransport())
        let config = connection()
        store.testModelConnection(config, audioURL: nil)
        let first = try #require(store.activeConnectionTest(for: config.id))
        while !store.canStart { await Task.yield() }
        #expect(store.activeConnectionTest(for: config.id) == nil)
        store.testModelConnection(config, audioURL: nil)
        let current = try #require(store.activeConnectionTest(for: config.id))
        #expect(store.activeConnectionTest(for: UUID()) == nil)
        await store.cancelConnectionTest(first)
        #expect(first != current && store.phase == .loading)
        await store.cancelConnectionTest(current)
        #expect(store.canStart)
        store.scheduleFixedTextTest(after: .seconds(30))
        #expect(store.activeConnectionTest(for: config.id) == nil)
        await store.cancelConnectionTest(current)
        #expect(store.phase == .loading)
        await store.cancel()
    }

    @Test func switchingToCloudReleasesColdWorkerAfterEmptyResult() async throws {
        let local = LocalFixtureTranscriber(silent: true)
        let store = AppStore(service: local, preferences: nil, modelCredentials: MemoryModelCredentials(),
                             audioCleaner: { _ in })
        store.warmUp()
        await store.cancel()
        try #require(store.modelState == .notLoaded)
        await store.transcribePrepared(URL(fileURLWithPath: "/fixture.wav"))
        try #require(await local.calls == 1)
        let prior = await local.steps
        try store.saveAndSelectModelConnection(connection(.transcription), apiKey: nil)
        try store.selectModelService(nil, for: .transcription)
        while !store.canStart { await Task.yield() }
        #expect(await local.steps == prior + ["release", "load"])
        await store.shutdown()
    }

    @Test func switchingToCloudReleasesWorkerBeforeLocalReload() async throws {
        let local = LocalFixtureTranscriber()
        let store = AppStore(service: local, preferences: nil, modelCredentials: MemoryModelCredentials())
        store.warmUp()
        while !store.canStart { await Task.yield() }
        let config = connection(.transcription)
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .transcription)
        #expect(store.transcriptionReady && store.modelState == .notLoaded)
        try store.selectModelService(nil, for: .transcription)
        while !store.canStart { await Task.yield() }
        #expect(await local.steps == ["load", "release", "load"])
        #expect(store.transcriptionReady)
        await store.shutdown()
    }

    @Test func cancellingConnectionTestClearsProgressAndDoesNotStoreAResult() async throws {
        let transport = MockModelTransport(delay: .seconds(30))
        let store = AppStore(service: LocalFixtureTranscriber(), preferences: nil, modelCredentials: MemoryModelCredentials(), modelTransport: transport)
        let config = connection()
        try store.saveModelConnection(config, apiKey: nil)
        store.testModelConnection(config.id)
        for _ in 0..<100 {
            if await !transport.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await transport.requests.count == 1)
        await store.cancel()
        #expect(await transport.cancelled)
        #expect(store.connectionTestMessage == L("已取消 · 未发出粘贴"))
        #expect(store.transcript.isEmpty)
        #expect(store.sessionHistory.isEmpty)
        #expect(store.phase == .ready)
        await store.shutdown()
    }

    @Test func cancelCloudRequestBlocksLateResultAndConfigurationChanges() async throws {
        let transport = MockModelTransport(delay: .seconds(30))
        let store = AppStore(service: LocalFixtureTranscriber(), preferences: nil, modelCredentials: MemoryModelCredentials(), modelTransport: transport,
                             audioPreparer: { $0 }, audioCleaner: { _ in })
        let config = connection()
        try store.saveModelConnection(config, apiKey: nil)
        try store.selectModelService(config.id, for: .polishing)
        store.setPolishingEnabled(true)
        store.importAudio(URL(fileURLWithPath: "/fixture.wav"))
        for _ in 0..<100 {
            if await !transport.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(throws: CloudServiceError.busy) { try store.selectModelService(nil, for: .polishing) }
        await store.cancel()
        #expect(await transport.cancelled)
        #expect(store.sessionHistory.isEmpty)
        #expect(store.phase == .ready)
        await store.shutdown()
    }
}

struct CloudModelWireTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXINK_TEST_HTTP_BASE_URL"] != nil))
    func sequentialRequestsReuseConnectionWithoutSharingCredentials() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["VOXINK_TEST_HTTP_BASE_URL"])
        let url = try #require(URL(string: base + "/connection"))
        try #require(url.host == "127.0.0.1")
        let transport = ModelURLSessionTransport()
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer wire-fixture", forHTTPHeaderField: "Authorization")
        let (_, first) = try await transport.send(request)
        let port = try #require(first.value(forHTTPHeaderField: "X-Fixture-Port"))
        #expect(first.value(forHTTPHeaderField: "X-Fixture-Has-Credentials") == "yes")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        let (_, second) = try await transport.send(request)
        #expect(second.value(forHTTPHeaderField: "X-Fixture-Port") == port)
        #expect(second.value(forHTTPHeaderField: "X-Fixture-Has-Credentials") == nil)
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXINK_TEST_HTTP_BASE_URL"] != nil))
    func realURLSessionRunsCustomAudioThroughResponsesPolishing() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["VOXINK_TEST_HTTP_BASE_URL"])
        try #require(URL(string: base)?.host == "127.0.0.1")
        let audio = try signalFixture()
        defer { try? FileManager.default.removeItem(at: audio) }
        let store = AppStore(service: LocalFixtureTranscriber(), preferences: nil,
                             modelCredentials: MemoryModelCredentials(), modelTransport: ModelURLSessionTransport(),
                             cloudSpeechDetector: { _ in true }, audioCleaner: { _ in })
        var polish = connection()
        polish.baseURL = base
        polish.polishingProtocol = .volcengine
        try store.saveAndSelectModelConnection(polish, apiKey: "wire-fixture")
        store.setSpeechLanguage(.cantonese)
        for format in [TranscriptionProtocol.responses, .chat, .qwenASR] {
            var speech = connection(.transcription)
            speech.baseURL = base
            speech.transcriptionProtocol = format
            try store.saveAndSelectModelConnection(speech, apiKey: "wire-fixture")
            await store.transcribePrepared(audio)
            #expect(store.rawTranscript == "明天开会")
            #expect(store.transcript == "明天开会。")
            #expect(store.modelServices.polishingID == polish.id)
            let entry = try #require(store.sessionHistory.first)
            #expect(entry.recognitionDuration > .zero)
            let polishDuration = try #require(entry.polishDuration)
            #expect(polishDuration > .zero)
            #expect(entry.pasteDuration == nil)
            #expect(entry.timingSummary.contains(L("润色")))
            #expect(!entry.timingSummary.contains(L("写入")))
            speech.baseURL = base + "/redirect"
            let client = CloudModelClient(connection: speech, apiKey: "wire-fixture", transport: ModelURLSessionTransport())
            await #expect(throws: CloudServiceError.http(307)) { try await client.transcribe(url: audio, language: .english) }
        }
        await store.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXINK_TEST_HTTP_BASE_URL"] != nil))
    func realURLSessionPostsJSONMultipartAndRefusesRedirects() async throws {
        let base = try #require(ProcessInfo.processInfo.environment["VOXINK_TEST_HTTP_BASE_URL"])
        // This opt-in fixture must be local; it never uses account credentials.
        let host = try #require(URL(string: base)?.host)
        #expect(host == "127.0.0.1")
        guard host == "127.0.0.1" else { return }
        var config = connection(); config.baseURL = base
        let transport = ModelURLSessionTransport()
        let client = CloudModelClient(connection: config, apiKey: "wire-fixture", transport: transport)
        let result = try await client.polish("明天开会", language: .mandarin)
        #expect(result.accepted)
        #expect(result.text == "明天开会。")
        let audio = try signalFixture()
        defer { try? FileManager.default.removeItem(at: audio) }
        config.purpose = .transcription
        let transcript = try await CloudModelClient(connection: config, apiKey: "wire-fixture", transport: transport).transcribe(url: audio, language: .english)
        #expect(transcript == "File transcription fixture.")
        config.purpose = .polishing
        config.baseURL = base + "/redirect"
        await #expect(throws: CloudServiceError.http(307)) {
            try await CloudModelClient(connection: config, apiKey: "wire-fixture", transport: transport).polish("明天开会", language: .mandarin)
        }
    }
}
