import VoxInkCore
import SwiftUI

struct SessionTranscript: Identifiable {
    let id = UUID()
    let text: String
    let original: String?
    let date: Date
    let recognitionDuration: Duration
    let polishDuration: Duration?
    var pasteDuration: Duration?
    var audioID: UUID?

    init(text: String, original: String, date: Date, recognitionDuration: Duration, polishDuration: Duration?) {
        self.text = text
        self.original = original == text ? nil : original
        self.date = date
        self.recognitionDuration = recognitionDuration
        self.polishDuration = polishDuration
    }

    var timingSummary: String {
        let locale = Locale(identifier: Localization.language.rawValue)
        func format(_ duration: Duration) -> String {
            if duration < .seconds(1) {
                let milliseconds: Duration.UnitsFormatStyle = .units(allowed: [.milliseconds], width: .narrow).locale(locale)
                if duration < .milliseconds(1) { return "<" + Duration.milliseconds(1).formatted(milliseconds) }
                return duration.formatted(milliseconds)
            }
            return duration.formatted(.units(allowed: [.seconds], width: .narrow,
                                             fractionalPart: .show(length: 2)).locale(locale))
        }
        var parts = [L("识别") + " " + format(recognitionDuration)]
        if let polishDuration { parts.append(L("润色") + " " + format(polishDuration)) }
        if let pasteDuration { parts.append(L("写入") + " " + format(pasteDuration)) }
        return parts.joined(separator: " · ")
    }

    func displayedText(original: Bool) -> String { original ? self.original ?? text : text }
}

struct SessionHistoryView: View {
    @Environment(\.colorScheme) private var scheme
    private var theme: VoxInkTheme { VoxInkTheme(scheme: scheme) }
    @ObservedObject var store: AppStore
    @Binding var statistics: Bool
    @State private var confirmingClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            WorkspaceHeading(title: statistics ? L("使用统计") : L("转录历史"),
                             subtitle: L("仅本次启动可见，退出后清除。"))
                .padding(.bottom, 4)
            Picker(L("历史"), selection: $statistics) {
                Text(L("记录")).tag(false)
                Text(L("统计")).tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260)
            if statistics {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { metrics }
                    VStack(spacing: 16) { metrics }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Label(L("关于这些数字"), systemImage: "chart.bar.xaxis").font(.headline)
                    Text(L("每次非空识别计为一次，包含导入与重试；不代表已成功写入目标应用。"))
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(22).writingSurface()
            } else if store.sessionHistory.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 30, weight: .light))
                        .foregroundStyle(theme.accent).frame(width: 70, height: 70)
                        .background(theme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 22))
                    Text(L("从第一句话开始")).font(.title3.weight(.semibold))
                    Text(L("完成一次录音或导入后，\n识别结果会按时间保留在这里。"))
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, minHeight: 270).writingSurface()
            } else {
                HStack(spacing: 6) {
                    Text(store.sessionHistory.count == 1 ? L("1 条转录") : L("\(store.sessionHistory.count) 条转录"))
                        .font(.callout.weight(.medium))
                    Text("·").foregroundStyle(.tertiary)
                    Text(verbatim: store.sessionCharacterCount == 1 ? L("1 字符") : "\(store.sessionCharacterCount.formatted()) \(L("字符"))")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("清空历史…"), systemImage: "trash") { confirmingClear = true }
                        .buttonStyle(.plain).foregroundStyle(.secondary).font(.callout)
                        .disabled(!store.canStart)
                }
                LazyVStack(spacing: 12) {
                    ForEach(store.sessionHistory) { entry in
                        HistoryEntryView(entry: entry, canCopy: store.canStart) { original in
                            store.copyHistory(entry, original: original)
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: store.sessionHistory.first?.id) { confirmingClear = false }
        .alert(L("清空转录历史？"), isPresented: $confirmingClear) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空历史"), role: .destructive) { store.clearSessionHistory() }
        } message: {
            Text(L("将清除本次启动的历史和统计。工作台当前结果和未完成录音会保留。"))
        }
    }

    @ViewBuilder private var metrics: some View {
        metric(L("成功识别"), value: store.sessionHistory.count, unit: L("次"), icon: "waveform")
        metric(L("识别字符"), value: store.sessionCharacterCount, unit: L("字符"), icon: "textformat.abc")
    }

    private func metric(_ title: String, value: Int, unit: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            Label(title, systemImage: icon).font(.callout).foregroundStyle(theme.accent)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value.formatted()).font(.system(size: 52, weight: .semibold, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                if Localization.language != .english {
                    Text(unit).font(.caption).foregroundStyle(.secondary)
                }
            }
        }.frame(minWidth: 180, maxWidth: .infinity, alignment: .leading).padding(24).writingSurface()
    }
}

private struct HistoryEntryView: View {
    let entry: SessionTranscript
    let canCopy: Bool
    let copy: (Bool) -> Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var original = false
    @State private var expanded = false
    @State private var copied: Bool?

    var body: some View {
        let theme = VoxInkTheme(scheme: scheme)
        let text = entry.displayedText(original: original)
        let long = text.prefix(141).count > 140 || text.lazy.filter(\.isNewline).prefix(5).count == 5
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { timestamp; Spacer(); versions; copyButton }
                VStack(alignment: .leading, spacing: 8) {
                    HStack { timestamp; Spacer(); copyButton }
                    versions
                }
            }
            if let copied {
                Label(copied ? L("已复制") : L("复制失败，请重试"), systemImage: copied ? "checkmark" : "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(copied ? theme.accent : theme.caution)
            }
            Text(verbatim: text).font(.transcriptBody(size: 15)).lineSpacing(6)
                .lineLimit(long && !expanded ? 4 : nil).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Button(expanded ? L("收起") : L("展开全文"), systemImage: expanded ? "chevron.up" : "chevron.down") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
                }.buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(theme.accent)
            }
        }
        .padding(20).writingSurface()
        .onChange(of: original) { copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = nil
        }
    }

    private var timestamp: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.date.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 14, weight: .medium, design: .monospaced)).foregroundStyle(VoxInkTheme(scheme: scheme).accent)
            Text(entry.date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
        }.fixedSize().help(entry.timingSummary)
    }

    @ViewBuilder private var versions: some View {
        if entry.original != nil {
            Picker(L("转录历史"), selection: $original) {
                Text(L("整理结果")).tag(false)
                Text(L("原文")).tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    private var copyButton: some View {
        Button { copied = copy(original) } label: { Image(systemName: "doc.on.doc") }
            .accessibilityLabel(L("复制 \(entry.date.formatted(date: .omitted, time: .shortened)) 的转录"))
            .help(L("复制")).disabled(!canCopy)
    }
}
