import Foundation
import Testing
@testable import VoxInkUI

struct ModelProviderPresetTests {
    @Test func legacyFileUploadsNeverChangeProtocolBasedOnHostname() throws {
        var old = ModelConnection()
        old.purpose = .transcription
        old.baseURL = ModelProviderPreset.volcengine.baseURL
        let json = try JSONEncoder().encode(old)
        #expect(!String(decoding: json, as: UTF8.self).contains("transcriptionProtocol"))
        let decoded = try JSONDecoder().decode(ModelConnection.self, from: json)
        #expect(decoded.audioProtocol == .multipart)
        #expect(try decoded.endpointURL().path == "/api/v3/audio/transcriptions")
        #expect(ModelProviderPreset.matching(decoded) == .custom)
    }

    @Test func customProtocolChangesPreserveBaseAndGuardSavedKey() throws {
        var config = ModelConnection()
        config.purpose = .transcription
        config.baseURL = "https://models.example/tenant/v1/audio/transcriptions"
        var draft = ModelConnectionDraft(connection: config, isExisting: true)
        draft.selectTranscriptionProtocol(.responses)
        #expect(draft.endpointChanged)
        #expect(try draft.connection.endpointURL().absoluteString == "https://models.example/tenant/v1/responses")
        #expect(try ModelCatalog.url(for: draft.connection).path == "/tenant/v1/models")
        draft.selectTranscriptionProtocol(.chat)
        #expect(try draft.connection.endpointURL().path == "/tenant/v1/chat/completions")
        draft.selectPurpose(.polishing)
        #expect(draft.connection.transcriptionProtocol == nil)
        draft.selectPolishingProtocol(.volcengine)
        #expect(try draft.connection.endpointURL().path == "/tenant/v1/responses")
        #expect(ModelProviderPreset.matching(draft.connection) == .custom)
    }

    @Test func providerOptionsAreReadyBeforeSetupAndReuseSavedAccountsByPurpose() {
        var settings = ModelServiceSettings()
        #expect(settings.providerOptions(for: .polishing).map(\.provider) == ModelProviderPreset.available(for: .polishing))
        let ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        var first = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        first.name = "Work"
        var second = first
        second.id = UUID()
        second.name = "Personal"
        var custom = ModelConnection()
        custom.name = "Private server"
        custom.baseURL = "https://models.example/v1"
        settings.connections = [first, second, ark, custom]
        let polish = settings.providerOptions(for: .polishing)
        let speech = settings.providerOptions(for: .transcription)
        #expect(polish.filter { $0.provider == .volcengine }.map(\.connection) == [ark])
        #expect(polish.first { $0.provider == .volcengine }?.title == ModelProviderPreset.volcengine.title)
        #expect(polish.filter { $0.provider == .custom }.map(\.connection) == [custom, nil])
        #expect(speech.filter { $0.provider == .siliconFlow }.map(\.title) == ["Work", "Personal"])
        #expect(speech.filter { $0.provider == .siliconFlow }.map(\.connection) == [first, second])
        #expect(speech.filter { $0.provider == .volcengine }.map(\.connection) == [nil])
        #expect(ark.model == "doubao-seed-2-1-lite-260915")
    }

    @Test func modelDisplayNamesRequireAnExactPresetMatch() {
        let ark = ModelProviderPreset.volcengine
        let id = ark.model(for: .polishing)
        #expect(ark.modelTitle(for: id, purpose: .polishing) != nil)
        #expect(ark.modelTitle(for: id, purpose: .transcription) == nil)
        #expect(ark.modelTitle(for: id + "-other", purpose: .polishing) == nil)
        #expect(ark.modelTitle(for: "ep-personal", purpose: .polishing) == nil)
        #expect(ModelProviderPreset.custom.modelTitle(for: id, purpose: .polishing) == nil)
    }

    @Test func siliconFlowDefaultsUseVerifiedQwenModels() throws {
        let speech = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        let polish = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        #expect(speech.model == "Qwen/Qwen3-ASR-1.7B")
        #expect(polish.model == "Qwen/Qwen3.5-122B-A10B")
        #expect(try polish.extraBody()["enable_thinking"] as? Bool == false)
        #expect(try polish.extraBody()["temperature"] as? Double == 0.2)
    }

    @Test func credentialReusePrefersSelectedProviderAccountAndExcludesCustomHosts() {
        var settings = ModelServiceSettings()
        let first = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        let selected = ModelProviderPreset.siliconFlow.makeConnection(for: .transcription)
        settings.connections = [first, selected]
        settings.transcriptionID = selected.id
        var target = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        #expect(settings.credentialSource(for: target)?.id == selected.id)
        target.baseURL += "/different-account"
        #expect(settings.credentialSource(for: target) == nil)
        #expect(settings.credentialSource(for: ModelProviderPreset.openAI.makeConnection(for: .polishing)) == nil)
    }

    @Test func audioCatalogOnlyIncludesCompatibleProviders() {
        #expect(ModelProviderPreset.available(for: .transcription) ==
                [.siliconFlow, .openAI, .dashScope, .volcengine, .gemini, .groq, .openRouter, .custom])
        #expect(ModelProviderPreset.available(for: .polishing).count == 11)
    }

    @Test func audioProvidersUseTheirOwnWireFormatsAndCatalogRoots() throws {
        for (provider, path) in [(ModelProviderPreset.volcengine, "responses"), (.openRouter, "responses"),
                                 (.gemini, "chat/completions"), (.dashScope, "chat/completions")] {
            let config = provider.makeConnection(for: .transcription)
            #expect(try config.endpointURL().absoluteString == provider.baseURL + "/" + path)
            #expect(ModelProviderPreset.matching(config) == provider)
            #expect(try ModelCatalog.url(for: config).path.hasSuffix("/models"))
            #expect(try JSONDecoder().decode(ModelConnection.self, from: JSONEncoder().encode(config)) == config)
        }
        let router = ModelProviderPreset.openRouter.makeConnection(for: .transcription)
        #expect(try ModelCatalog.url(for: router).query == "input_modalities=audio&output_modalities=text")
    }

    @Test(arguments: ModelProviderPreset.allCases.filter { $0 != .custom })
    func presetsUseValidHTTPSPolishingEndpoints(provider: ModelProviderPreset) throws {
        var connection = provider.makeConnection(for: .polishing)
        if connection.model.isEmpty { connection.model = "account-selected-model" }
        try connection.validate()
        let endpoint = try connection.endpointURL()
        #expect(endpoint.scheme == "https")
        #expect(endpoint.path.hasSuffix(provider == .volcengine ? "/responses" : "/chat/completions"))
        #expect(provider.consoleURL?.scheme == "https")
        #expect(provider.documentationURL?.scheme == "https")
    }

    @Test func volcengineEditorUsesResponsesAndKeepsLegacyChatConnections() throws {
        var ark = ModelProviderPreset.volcengine.makeConnection(for: .polishing)
        ark.model = "endpoint-id"
        let encoded = try JSONEncoder().encode(ark)
        #expect(try JSONDecoder().decode(ModelConnection.self, from: encoded) == ark)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "polishingProtocol")
        let saved = try JSONDecoder().decode(ModelConnection.self, from: JSONSerialization.data(withJSONObject: legacy))
        var draft = ModelConnectionDraft(connection: saved, isExisting: true)
        #expect(draft.provider == .volcengine)
        #expect(try saved.endpointURL().path == "/api/v3/chat/completions")
        draft.selectProvider(.openAI)
        draft.selectProvider(.volcengine)
        #expect(try draft.connection.endpointURL().path == "/api/v3/responses")
        draft.connection.baseURL = try draft.connection.endpointURL().absoluteString
        #expect(try draft.connection.endpointURL().path == "/api/v3/responses")
        #expect(try ModelCatalog.url(for: draft.connection).absoluteString == "https://ark.cn-beijing.volces.com/api/v3/models")
        draft.selectProvider(.openAI)
        #expect(try draft.connection.endpointURL().path == "/v1/chat/completions")
    }

    @Test(arguments: [ModelProviderPreset.siliconFlow, .openAI, .groq])
    func audioPresetsHaveModelsAndAudioEndpoints(provider: ModelProviderPreset) throws {
        let connection = provider.makeConnection(for: .transcription)
        try connection.validate()
        #expect(try connection.endpointURL().path.hasSuffix("/audio/transcriptions"))
        #expect(try connection.extraBody().isEmpty)
    }

    @Test func editingLegacyConnectionDoesNotReplaceSettings() {
        var saved = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        saved.name = "My connection"
        saved.model = "custom-model"
        saved.timeoutSeconds = 45
        saved.extraBodyJSON = #"{"temperature":0.2}"#
        let draft = ModelConnectionDraft(connection: saved, isExisting: true)
        #expect(draft.provider == .siliconFlow)
        #expect(draft.connection == saved)
        #expect(!draft.needsKey)
        #expect(draft.canSave)
    }

    @Test func switchingProviderResetsUnsavedCredentialAndParameters() {
        var draft = ModelConnectionDraft(connection: ModelProviderPreset.siliconFlow.makeConnection(for: .polishing), isExisting: true)
        let id = draft.connection.id
        draft.apiKey = "test-only-not-a-credential"
        draft.selectProvider(.openAI)
        #expect(draft.connection.id == id)
        #expect(draft.connection.baseURL == ModelProviderPreset.openAI.baseURL)
        #expect(draft.connection.model == "gpt-4.1-mini")
        #expect(draft.connection.extraBodyJSON == "{}")
        #expect(draft.apiKey.isEmpty)
        #expect(draft.endpointChanged)
        #expect(draft.needsKey)
        #expect(!draft.canSave)
    }

    @Test func purposeChangeDoesNotAdvertiseUnsupportedAudioEndpoint() {
        var draft = ModelConnectionDraft(connection: ModelProviderPreset.deepSeek.makeConnection(for: .polishing), isExisting: false)
        draft.selectPurpose(.transcription)
        #expect(draft.provider == .custom)
        #expect(draft.connection.baseURL.isEmpty)
        #expect(draft.connection.model.isEmpty)
        #expect(!draft.canSave)
    }

    @Test func supportedPurposeChangeUpdatesModelAndPreservesIdentity() {
        var draft = ModelConnectionDraft(connection: ModelProviderPreset.siliconFlow.makeConnection(for: .polishing), isExisting: false)
        let id = draft.connection.id
        draft.selectPurpose(.transcription)
        #expect(draft.provider == .siliconFlow)
        #expect(draft.connection.id == id)
        #expect(draft.connection.model == "Qwen/Qwen3-ASR-1.7B")
        #expect(draft.connection.extraBodyJSON == "{}")
    }

    @Test func customConnectionsStayEditableWithoutAuthentication() {
        var connection = ModelConnection()
        connection.name = "Local server"
        connection.baseURL = "http://localhost:8000/v1"
        connection.model = "local-model"
        let draft = ModelConnectionDraft(connection: connection, isExisting: false)
        #expect(draft.provider == .custom)
        #expect(draft.canSave)
    }

    @Test func newCloudConnectionRequiresCredentialButSelectingCustomPreservesFields() {
        var draft = ModelConnectionDraft(connection: ModelProviderPreset.openAI.makeConnection(for: .polishing), isExisting: false)
        #expect(draft.needsKey)
        draft.apiKey = "test-only-not-a-credential"
        #expect(draft.canSave)
        let connection = draft.connection
        draft.selectProvider(.custom)
        #expect(draft.connection == connection)
    }

    @Test func providerMatchingRequiresExactEndpoint() {
        var connection = ModelProviderPreset.siliconFlow.makeConnection(for: .polishing)
        connection.baseURL = "https://api.siliconflow.cn/v1/chat/completions"
        #expect(ModelProviderPreset.matching(connection) == .siliconFlow)
        connection.baseURL = "https://api.siliconflow.cn.untrusted.example/v1"
        #expect(ModelProviderPreset.matching(connection) == .custom)
    }

    @Test func changingModelClearsOnlyUntouchedPresetParameters() {
        var draft = ModelConnectionDraft(connection: ModelProviderPreset.siliconFlow.makeConnection(for: .polishing), isExisting: false)
        draft.updateModel("another-model")
        #expect(draft.connection.extraBodyJSON == "{}")
        draft.connection.extraBodyJSON = #"{"temperature":0.3}"#
        draft.updateModel("my-model")
        #expect(draft.connection.extraBodyJSON == #"{"temperature":0.3}"#)
    }
}
