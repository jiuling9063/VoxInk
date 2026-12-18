import VoxInkCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct ContentView: View {
    private let sidebarInset: CGFloat = 12
    @Environment(\.colorScheme) private var scheme
    private var theme: VoxInkTheme { VoxInkTheme(scheme: scheme) }
    @ObservedObject private var store: AppStore
    @State private var preview: SessionTranscript?
    @State private var importing = false
    @State private var pendingDeletion: UUID?
    @State private var showingOriginal = false
    @State private var copyFeedback: String?
    @State private var recentCopyID: UUID?
    @StateObject private var navigation: WorkspaceNavigation
    private var page: WorkspacePage {
        get { navigation.page }
        nonmutating set { navigation.page = newValue }
    }

    public init(store: AppStore) {
        self.store = store
        _navigation = StateObject(wrappedValue: WorkspaceNavigation())
    }

    init(store: AppStore, navigation: WorkspaceNavigation) {
        self.store = store
        _navigation = StateObject(wrappedValue: navigation)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !store.clipboardCleanupWarning.isEmpty {
                HStack(spacing: 12) {
                    Label(store.clipboardCleanupWarning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(theme.caution).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("好")) { store.dismissClipboardWarning() }
                }.font(.callout).padding(12).background(theme.caution.opacity(0.07))
            }
            ScrollViewReader { scroll in
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                    ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        sidebarSection(L("工作空间"), top: 0)
                        navigation(L("工作台"), icon: "rectangle.grid.2x2", destination: .input, alsoSelectedOn: [.result])
                        navigation(L("历史"), icon: "clock", destination: .history)
                        sidebarSection(L("设置"), top: 22)
                        navigation(L("识别与润色"), icon: "waveform", destination: .engine, alsoSelectedOn: [.polish])
                        navigation(L("输入与远程"), icon: "command", destination: .shortcut)
                        navigation(L("文字与词典"), icon: "text.badge.checkmark", destination: .postprocess)
                    }.buttonStyle(.plain).padding(.vertical, 12).padding(.top, 18)
                    }.scrollIndicators(.hidden)
                    sidebarFooter
                    }
                    .labelStyle(SidebarLabelStyle())
                    .padding(.horizontal, sidebarInset)
                    .frame(width: 192).workspaceChrome()
                    Divider()
                switch page {
                case .engine, .shortcut, .postprocess, .polish, .help:
                    WorkspaceSettingsView(store: store, page: page) { page = .input }.id(page)
                case .input, .history, .result:
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if page == .history {
                            SessionHistoryView(store: store, statistics: $navigation.statistics)
                        } else if page == .result {
                            WorkspaceHeading(title: L("本次结果"), subtitle: "")
                            result.padding(22).writingSurface()
                        } else {
                        if store.isShowingSetup {
                            if store.phase == .recording {
                                recordingControls.padding(16).writingSurface().id("activity")
                            }
                            SetupView(store: store).id("setup")
                        }
                        else {
                            WorkspaceHeading(title: L("语音工作台"), subtitle: "")
                            if let notice = store.deviceNotice {
                                Text(notice).foregroundStyle(theme.caution)
                                    .onDisappear { store.deviceNotice = nil }
                            }
                            statusHero
                        }
                        retainedRecording
                        if !store.isShowingSetup || (store.canStart && !store.transcript.isEmpty && !store.setupTrialCanConfirm) {
                            result.padding(22).writingSurface().id("result")
                        }
                        if !store.isShowingSetup { recentHistory }
                        #if DEBUG
                        if !store.isShowingSetup { diagnostics }
                        #endif
                        }
                    }.workspacePageMargins()
                }
                .id(page)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if page == .input && store.isShowingSetup { SetupNavigationView(store: store) }
                }
                .onChange(of: store.setupProgress.step) { _, _ in
                    if store.isShowingSetup { scroll.scrollTo("setup", anchor: .top) }
                }
                .onChange(of: store.phase) { _, phase in
                    if phase == .recording && page == .input { scroll.scrollTo("activity", anchor: .top) }
                }
                .onChange(of: store.transcript) { _, text in
                    showingOriginal = false
                    if !text.isEmpty { scroll.scrollTo(store.isShowingSetup ? "setup" : "result", anchor: .top) }
                }
                .onChange(of: preview?.id) { _, id in
                    if id != nil { scroll.scrollTo("result", anchor: .top) }
                }
                .onChange(of: store.retainedAudio?.id) { _, id in
                    if id != nil { scroll.scrollTo("activity", anchor: .top) }
                }
                }
                }
            }
        }
        .onChange(of: store.sessionHistory.first?.id) { preview = nil; showingOriginal = false; copyFeedback = nil }
        .onChange(of: showingOriginal) { copyFeedback = nil }
        .onChange(of: preview?.id) { copyFeedback = nil; showingOriginal = false }
        .task(id: copyFeedback) {
            guard copyFeedback != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copyFeedback = nil
        }
        .tint(theme.accent)
        .buttonStyle(VoxInkButtonStyle())
        .background(theme.background)
        .frame(minWidth: 620, minHeight: 520)
        .onChange(of: store.phase) { _, phase in
            if phase == .failed { page = .input }
        }
        .alert(L("删除保留录音？"), isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { id in
            Button(L("取消"), role: .cancel) {}
            Button(L("删除保留录音"), role: .destructive) { store.deleteRetainedAudio(ifMatching: id) }
        } message: { _ in
            Text(L("删除后不能再重试这段录音。已识别的文字会保留。"))
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { store.importAudio(url) }
        }
    }

    private func sidebarSection(_ title: String, top: CGFloat) -> some View {
        Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, sidebarInset).padding(.top, top).padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private var appVersion: String {
        "VoxInk \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? L("开发版"))"
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { page = .help } label: {
                Label(L("使用方法"), systemImage: "questionmark.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(page == .help ? theme.accent : Color.secondary)
            .accessibilityAddTraits(page == .help ? .isSelected : [])
            HStack(spacing: 6) {
                Text(appVersion).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let version = store.availableVersion {
                    Button { page = .help } label: { Image(systemName: "arrow.up.circle.fill") }
                        .buttonStyle(.plain).help(L("有新版本 \(version)")).accessibilityLabel(L("有新版本 \(version)"))
                }
            }
        }
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, sidebarInset).padding(.vertical, 12)
    }

    private func navigation(_ title: String, icon: String, destination: WorkspacePage,
                            alsoSelectedOn: [WorkspacePage] = []) -> some View {
        let selected = page == destination || alsoSelectedOn.contains(page)
        return Button {
            page = destination
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, sidebarInset).padding(.vertical, 8)
                .foregroundStyle(selected ? theme.accent : theme.ink.opacity(0.7))
                .background(selected ? theme.accent.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: VoxInkTheme.Radius.icon))
                .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
            .help(title)
    }

    private struct SidebarLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 8) {
                configuration.icon.frame(width: 16, alignment: .leading)
                configuration.title
            }
        }
    }

    /// Keycap guidance, the trial controls and the input pipeline: the one place that shows readiness.
    private var statusHero: some View {
        VStack(alignment: .leading, spacing: 18) {
            if store.setupHandoffVisible { Text(L("好了，以后这样用")).font(.headline) }
            if store.transcriptionPreparing && store.canStart {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(store.setupDownloadSummary ?? store.transcriptionStatus).font(.headline)
                    if let token = store.modelPreparationID {
                        Button(L("取消准备")) { Task { await store.cancelModelPreparation(token) } }
                    }
                }
            } else if store.shortcutAvailable {
                dailyInstruction
            } else {
                Text(store.shortcutStatus).font(.headline)
                Button(L("输入与远程")) { page = .shortcut }
            }
            if !store.setupHandoffVisible { recordingControls }
            InputPipelineView(store: store) { page = $0 }
            if store.setupHandoffVisible {
                if store.setupProgress.usage.needsRemote { Text(L("换远程工具后，可在“使用方法”中重新检查。")).font(.caption) }
                Button(L("开始使用")) { store.setupHandoffVisible = false }
            }
        }.padding(22)
            .background(theme.ceramicGradient, in: RoundedRectangle(cornerRadius: VoxInkTheme.Radius.card))
            .writingSurface().id("activity")
    }

    private var dailyInstruction: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) { Keycap(title: store.shortcutCombination.title); instructionTitle }
                VStack(alignment: .leading, spacing: 8) { Keycap(title: store.shortcutCombination.title); instructionTitle }
            }
            Text(L("先点选输入框，再使用 \(store.shortcutCombination.title)。识别完成后，文字会自动写入。"))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

        }
    }

    private var instructionTitle: some View {
        Text(store.shortcutMode == .holdToTalk ? L("按住说话，松开写入。") : L("按一下说话，再按一下写入。"))
            .font(.system(size: 20, weight: .semibold)).tracking(-0.3).foregroundStyle(theme.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var recordingControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            if store.phase != .ready || (store.status != store.transcriptionStatus && ![L("准备就绪"), L("准备就绪 · 本地模型已加载")].contains(store.status)) {
                HStack(alignment: .top, spacing: 10) {
                    if !store.canStart && store.phase != .recording { ProgressView().controlSize(.small) }
                    else {
                        Image(systemName: store.phase == .failed ? "exclamationmark.circle" : "waveform")
                            .foregroundStyle(store.phase == .failed ? theme.caution : theme.accent)
                    }
                    Text(store.status).accessibilityIdentifier("dictationStatus")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if store.phase == .recording { Text(L("\(Int(store.elapsed)) / 60 秒")).monospacedDigit() }
                }
            }
            if store.phase == .recording { ProgressView(value: Double(store.level)).tint(theme.accent) }
            if let recovery = store.recovery {
                Text(recovery.guidance).font(.callout).foregroundStyle(.secondary)
                recoveryButton(recovery)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { recordingButtons }
                VStack(alignment: .leading, spacing: 10) { recordingButtons }
            }
            Text(L("窗口内试录与导入只展示结果；使用快捷键录音才会自动写入目标应用。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var recordingButtons: some View {
        Button(store.phase == .recording ? L("停止并识别") : L("开始录音"),
            systemImage: store.phase == .recording ? "stop.fill" : "mic.fill") {
            if store.phase == .recording { store.finishRecording() } else { store.beginRecording() }
        }.buttonStyle(VoxInkButtonStyle(prominent: true)).disabled(!store.canStartAudio && store.phase != .recording)
        Button(L("导入音频…"), systemImage: "doc.badge.plus") { importing = true }.disabled(!store.canStartAudio)
        if let token = store.cancellableOperationID {
            Button(L("取消")) { Task { await store.cancelOperation(token) } }
        }
    }

    @ViewBuilder private func recoveryButton(_ recovery: RecoveryAction) -> some View {
        switch recovery {
        case .installModel: Button(L("下载或继续安装")) { store.installModel() }.disabled(!store.canStart)
        case .reloadModel: Button(L("重新加载模型")) { store.warmUp() }.disabled(!store.canStart)
        case .microphone: Button(L("打开系统设置")) { store.openSystemSettings() }
        case .fieldUnavailable: Button(L("复制结果")) { store.copyResult() }
        case .pastePermission: Button(L("允许文字写入")) { store.requestPastePermission() }.disabled(!store.canStart)
        case .chooseAudio: Button(L("选择音频…")) { importing = true }.disabled(!store.canStart)
        case .configureService: Button(L("识别与润色")) { page = .engine }
        case .deviceDisconnected, .recordAgain, .checkTarget, .inspectClipboard, .checkInstallation: EmptyView()
        }
    }

    @ViewBuilder private var retainedRecording: some View {
        if let record = store.retainedAudio {
            VStack(alignment: .leading, spacing: 10) {
                Label(L("有一条未完成录音"), systemImage: "waveform.badge.exclamationmark")
                    .font(.headline)
                Text(L("保留至 \(record.expiresAt.formatted(date: .abbreviated, time: .shortened))。重试只展示文字，不会自动写入。"))
                    .font(.caption).foregroundStyle(.secondary)
                if store.localRetryAvailable {
                    Button(L("改用本地识别重试")) { store.retryRetainedAudio(useLocal: true) }.disabled(!store.canRetryAudio)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { recoveryControls }
                    VStack(alignment: .leading) { recoveryControls }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .writingSurface()
        }
        if let warning = store.recoveryStorageWarning {
            Label(warning, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(theme.caution)
        }
    }

    @ViewBuilder private var recoveryControls: some View {
        Button(L("重试识别")) { store.retryRetainedAudio() }.disabled(!store.canRetryAudio)
        Button(L("删除保留录音"), role: .destructive) { pendingDeletion = store.retainedAudio?.id }
            .disabled(!store.canStart)
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 12) {
            if preview == nil, let warning = store.conversionWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(theme.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { resultTitle; Spacer(minLength: 8); resultControls }
                VStack(alignment: .leading, spacing: 10) {
                    resultTitle
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { resultControls }
                        VStack(alignment: .leading, spacing: 8) { resultControls }
                    }
                }
            }
            if preview == nil && store.transcript.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "text.alignleft").foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(store.shortcutAvailable ? L("按 \(store.shortcutCombination.title) 说一句话，文字会出现在这里。") : L("录音或导入音频后，可在这里查看文字。"))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            } else {
                if preview == nil && !store.polishMessage.isEmpty {
                    Text(store.polishMessage).font(.caption).foregroundStyle(.secondary)
                }
                if let copyFeedback, recentCopyID == nil {
                    Text(copyFeedback).font(.callout).foregroundStyle(.secondary)
                }
                Text(verbatim: preview?.displayedText(original: showingOriginal) ?? (showingOriginal ? store.rawTranscript : store.transcript))
                    .font(.transcriptBody(size: 17)).lineSpacing(8).textSelection(.enabled)
                    .foregroundStyle(theme.ink)
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading).padding(.vertical, 6)
                if preview == nil && store.canPasteAgain {
                    Text(L("重新粘贴到 \(store.repasteTargetName ?? L("原目标应用"))，请先确认没有重复文字。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var resultTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(preview == nil ? L("识别结果") : L("转录历史")).font(.headline)
            if let entry = preview ?? store.sessionHistory.first, preview != nil || !store.transcript.isEmpty {
                Text(entry.date.formatted(date: .omitted, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var resultControls: some View {
        if preview != nil {
            Button(L("返回本次结果")) { preview = nil }
        }
        if preview?.original != nil || (preview == nil && !store.rawTranscript.isEmpty && store.rawTranscript != store.transcript && !store.transcript.isEmpty) {
            Picker(preview == nil ? L("本次结果") : L("转录历史"), selection: $showingOriginal) {
                Text(L("整理结果")).tag(false)
                Text(L("原文")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityLabel(preview == nil ? L("本次结果") : L("转录历史"))
        }
        if preview == nil && store.canPasteAgain {
            Button(L("重新粘贴")) { store.pasteAgain(original: showingOriginal) }
                .help(L("上次写入目标：\(store.repasteTargetName ?? L("原目标应用"))"))
        }
        Button(L("复制"), systemImage: "doc.on.doc") {
            recentCopyID = nil
            let success = preview.map { store.copyHistory($0, original: showingOriginal) } ?? store.copyResult(original: showingOriginal)
            copyFeedback = success ? L("已复制") : L("复制失败，请重试")
        }
            .buttonStyle(VoxInkButtonStyle(prominent: true))
            .disabled((preview == nil && store.transcript.isEmpty) || !store.canStart)
            .help(L("复制结果"))
    }

    /// The last few results below the card, so the workbench doubles as a short history.
    @ViewBuilder private var recentHistory: some View {
        let recent = Array(store.sessionHistory.prefix(3))
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L("最近")).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("查看全部")) { navigation.open("history") }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(theme.accent)
                }
                .padding(.bottom, 6)
                ForEach(recent) { entry in
                    if entry.id != recent.first?.id { Divider() }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(entry.date.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(theme.accent)
                            .frame(minWidth: 52, alignment: .leading)
                        Button { preview = entry; showingOriginal = false } label: {
                            Text(entry.text).lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(theme.ink.opacity(0.8))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                        if recentCopyID == entry.id, let copyFeedback {
                            Text(copyFeedback).font(.caption).foregroundStyle(.secondary)
                        }
                        Button {
                            recentCopyID = entry.id
                            copyFeedback = store.copyHistory(entry) ? L("已复制") : L("复制失败，请重试")
                        } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .help(L("复制")).accessibilityLabel(L("复制"))
                            .disabled(!store.canStart)
                    }
                    .font(.callout).padding(.vertical, 8)
                    .help(entry.text)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var diagnostics: some View {
        DisclosureGroup(L("开发验证工具")) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("只用于可清空的测试输入框，固定文字不会经过语音识别。"))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(L("3 秒后测试写入")) { store.scheduleFixedTextTest() }.disabled(!store.canStart)
                    Button(store.fixedTextTestArmed ? L("关闭固定文字测试") : L("准备固定文字测试")) { store.armFixedTextTest() }
                        .disabled(!store.canStart)
                }
            }.padding(.top, 8)
        }.font(.callout).foregroundStyle(.secondary)
    }
}
