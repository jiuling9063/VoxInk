import AppKit
import SwiftUI
import VoxInkCore

struct ModelConnectionEditor: View {
    @ObservedObject var store: AppStore
    @State private var draft: ModelConnectionDraft
    @State private var error = ""
    @State private var showsDraftTest = false
    @State private var advanced = false
    @State private var reuseKey: Bool
    @State private var confirmingDeletion = false
    @FocusState private var keyFocused: Bool
    @FocusState private var parametersFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    init(store: AppStore, connection: ModelConnection) {
        self.store = store
        let existing = store.modelServices.connections.contains { $0.id == connection.id }
        _draft = State(initialValue: ModelConnectionDraft(connection: connection, isExisting: existing))
        _reuseKey = State(initialValue: !existing && store.modelServices.credentialSource(for: connection) != nil)
    }

    private var credentialSource: ModelConnection? {
        draft.original == nil && !draft.clearKey ? store.modelServices.credentialSource(for: draft.connection) : nil
    }
    private var usesSavedKey: Bool { reuseKey && credentialSource != nil }
    private var canSave: Bool {
        (try? draft.connection.validate()) != nil && (!draft.needsKey || usesSavedKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(draft.provider.title).font(.title2.weight(.semibold))
                Text(draft.connection.purpose.title).foregroundStyle(.secondary)
            }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    keySection
                    if draft.provider == .custom { addressField }
                    if draft.connection.purpose == .transcription, draft.provider == .custom {
                        Picker("API", selection: Binding(get: { draft.connection.audioProtocol },
                                                         set: { draft.selectTranscriptionProtocol($0) })) {
                            ForEach(TranscriptionProtocol.allCases, id: \.self) { value in
                                Text(verbatim: value.title).tag(value)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("connectionTranscriptionProtocol")
                    } else if draft.connection.purpose == .polishing,
                              draft.provider == .custom || draft.provider == .volcengine {
                        Picker("API", selection: Binding(get: { draft.connection.polishingProtocol ?? .openai },
                                                         set: { draft.selectPolishingProtocol($0) })) {
                            Text(verbatim: "Responses API").tag(PolishingProtocol.volcengine)
                            Text(verbatim: "Chat Completions").tag(PolishingProtocol.openai)
                        }
                        .pickerStyle(.menu)
                    }
                    modelField
                    if (try? draft.connection.endpointURL())?.scheme == "http" {
                        Label(L("未加密连接，仅在可信的局域网中使用。"), systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(VoxInkTheme(scheme: scheme).caution)
                    }
                    advancedSection
                    Text(L("保存后立即选用。使用时会向此服务发送音频或文字，并可能产生 API 费用。"))
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(24)
            }.frame(height: advanced ? 450 : (draft.provider == .custom ? 430 : 330))
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if showsDraftTest, store.connectionTestConnectionID == draft.connection.id {
                    Text(store.connectionTestMessage).font(.caption).textSelection(.enabled)
                }
                if !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if let token = store.activeConnectionTest(for: draft.connection.id) {
                        Button(L("取消测试")) { Task { await store.cancelConnectionTest(token) } }
                    } else {
                        Button(draft.connection.purpose == .transcription ? L("选音频测试") : L("测试连接")) {
                            let audio = draft.connection.purpose == .transcription ? ModelServicePicker.chooseTestAudio() : nil
                            guard audio != nil || draft.connection.purpose == .polishing else { return }
                            showsDraftTest = true
                            store.testModelConnection(draft.connection, audioURL: audio, apiKey: usesSavedKey ? nil : draft.apiKey,
                                                      clearKey: draft.clearKey, reuseKeyFrom: usesSavedKey ? credentialSource?.id : nil)
                        }.disabled(!canSave || !store.canEditModelServices)
                    }
                    Spacer()
                    Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(L("保存并使用")) { save() }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(!store.canEditModelServices || !canSave)
                }
            }.padding(20)
        }.frame(width: 520)
        .onChange(of: draft.connection) { showsDraftTest = false }
        .onChange(of: draft.apiKey) { showsDraftTest = false }
        .onChange(of: draft.clearKey) { showsDraftTest = false }
        .onChange(of: usesSavedKey) { _, reuse in
            showsDraftTest = false
            if reuse { draft.apiKey = "" }
        }
        .confirmationDialog(L("删除此连接？正在使用时会切换回本地模型。"), isPresented: $confirmingDeletion) {
            Button(L("删除连接"), role: .destructive) {
                do {
                    try store.deleteModelConnection(draft.connection.id, useLocalIfSelected: true)
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let source = credentialSource {
                Toggle(L("复用已保存的密钥"), isOn: $reuseKey)
                    .onChange(of: reuseKey) { _, reuse in if reuse { draft.apiKey = "" } }
                if usesSavedKey {
                    Text(L("使用“\(source.name)”的密钥，无需再次填写。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !usesSavedKey {
                HStack {
                    Text("API Key").font(.subheadline.weight(.medium))
                    Spacer()
                    if let url = draft.provider.consoleURL { Link(L("获取密钥 ↗"), destination: url) }
                    Button(L("粘贴")) {
                        if let value = NSPasteboard.general.string(forType: .string) {
                            draft.apiKey = value.trimmingCharacters(in: .whitespacesAndNewlines)
                            keyFocused = true
                        }
                    }.disabled(draft.clearKey)
                }
                SecureField("API Key", text: $draft.apiKey, prompt: Text(
                    draft.original != nil && !draft.endpointChanged
                    ? L("已保存密钥；留空不修改") : L("在这里粘贴服务商的 API Key")))
                    .focused($keyFocused)
                    .modifier(WorkspaceInputSurface(focused: keyFocused))
                    .contentShape(Rectangle()).onTapGesture { keyFocused = true }
                    .disabled(draft.clearKey).accessibilityIdentifier("connectionAPIKey")
                Text(draft.endpointChanged ? L("接口地址已改变，请填写对应服务商的密钥。") : L("密钥安全保存在本机钥匙串。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var modelField: some View {
        VStack(alignment: .leading, spacing: 7) {
            WorkspaceRow(L("模型")) {
                ModelCatalogButton(connection: draft.connection, apiKey: draft.apiKey,
                                   canLoad: !draft.clearKey && (!draft.needsKey || usesSavedKey) && (try? draft.connection.endpointURL()) != nil,
                                   sourceID: usesSavedKey ? credentialSource?.id : nil, load: {
                    try await store.fetchModels(for: draft.connection, apiKey: usesSavedKey ? nil : draft.apiKey,
                                                clearKey: draft.clearKey, reuseKeyFrom: usesSavedKey ? credentialSource?.id : nil)
                }) { draft.updateModel($0) }
                .disabled(!store.canEditModelServices)
                .accessibilityIdentifier("connectionModel")
            }
            if draft.provider == .volcengine {
                Text(L("火山方舟可填写模型 ID 或已创建的推理接入点 ID。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if draft.connection.purpose == .transcription,
               [.chat, .responses].contains(draft.connection.audioProtocol) {
                Text(L("请选择支持音频输入和文字输出的模型。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var addressField: some View {
        field(L("接口地址")) {
            WorkspaceTextField(title: L("接口地址"), text: $draft.connection.baseURL,
                               prompt: "https://api.example.com/v1")
                .accessibilityIdentifier("connectionBaseURL")
        }
    }

    private var advancedSection: some View {
        DisclosureGroup(L("高级设置"), isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 16) {
                if draft.provider != .custom { addressField }
                field(L("连接名称")) {
                    WorkspaceTextField(title: L("连接名称"), text: $draft.connection.name, prompt: L("例如：日常润色"))
                }
                field(L("超时（秒）")) {
                    TextField(L("超时（秒）"), value: $draft.connection.timeoutSeconds, format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 100)
                }
                let invalidParameters = (try? draft.connection.extraBody()) == nil
                if draft.connection.purpose == .polishing || invalidParameters {
                    field(L("额外请求参数")) {
                        TextEditor(text: $draft.connection.extraBodyJSON)
                            .font(.system(.callout, design: .monospaced))
                            .scrollContentBackground(.hidden).frame(height: 72)
                            .focused($parametersFocused)
                            .modifier(WorkspaceInputSurface(focused: parametersFocused))
                            .accessibilityLabel(L("额外请求参数"))
                        if invalidParameters {
                            Text(CloudServiceError.invalidParameters.localizedDescription)
                                .font(.caption).foregroundStyle(VoxInkTheme(scheme: scheme).caution)
                        }
                    }
                }
                if let url = draft.provider.documentationURL(for: draft.connection.purpose) {
                    Link(L("接口文档"), destination: url)
                }
                if draft.original != nil {
                    Toggle(L("清除已存密钥"), isOn: $draft.clearKey)
                        .onChange(of: draft.clearKey) { _, clear in if clear { draft.apiKey = "" } }
                    Button(L("删除连接"), role: .destructive) { confirmingDeletion = true }
                        .disabled(!store.canEditModelServices)
                }
            }.padding(.top, 12)
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline.weight(.medium))
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func save() {
        do {
            try store.saveAndSelectModelConnection(draft.connection, apiKey: usesSavedKey ? nil : draft.apiKey,
                                                  clearKey: draft.clearKey,
                                                  reuseKeyFrom: usesSavedKey ? credentialSource?.id : nil)
            draft.apiKey = ""
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
