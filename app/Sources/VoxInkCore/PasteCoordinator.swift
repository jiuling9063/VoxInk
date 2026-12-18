import AppKit
import Carbon
import ApplicationServices
import Foundation

public enum RemotePasteTiming: String, CaseIterable, Sendable {
    case stable, faster, fast, experimental
    public var title: String {
        switch self {
        case .stable: L("稳定 · 2 秒")
        case .faster: L("较快 · 1.5 秒")
        case .fast: L("快速 · 1 秒")
        case .experimental: L("试验 · 0.7 秒")
        }
    }
    var delay: Duration {
        switch self {
        case .stable: .seconds(2)
        case .faster: .milliseconds(1500)
        case .fast: .seconds(1)
        case .experimental: .milliseconds(700)
        }
    }
}

public enum RemotePasteSystem: CaseIterable, Sendable {
    case windowsLinux, mac

    public var title: String { self == .mac ? "Mac" : "Windows / Linux" }
    public var shortcut: String { self == .mac ? "⌘V" : "Ctrl+V" }
    public var menuTitle: String { "\(title) · \(shortcut)" }
}

public struct RemoteApplicationProfile: Codable, Equatable, Identifiable, Sendable {
    public static let uuBundleID = "com.netease.uuremote"

    public var id: String { bundleID }
    public var defaultSystem: RemotePasteSystem {
        get { usesControl ? .windowsLinux : .mac }
        set { usesControl = newValue == .windowsLinux }
    }
    public let bundleID: String
    public let name: String
    public var usesControl: Bool
    public init(bundleID: String, name: String, usesControl: Bool = false) {
        self.bundleID = bundleID; self.name = name; self.usesControl = usesControl
    }
}

public struct PasteTarget: Sendable, Equatable {
    public let pid: Int32
    public let bundleID: String
    public let name: String
    var weChatWindowToken: UUID?
    var remoteWindowToken: UUID?
    public let remoteDeviceName: String?
    public let remoteUsesControl: Bool?

    public init(pid: Int32, bundleID: String, name: String, remoteDeviceName: String? = nil, remoteUsesControl: Bool? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.remoteDeviceName = remoteDeviceName
        self.remoteUsesControl = remoteUsesControl
    }
}

public enum PasteOutcome: Sendable, Equatable {
    case sent
    case sentWithCleanupFailure(String)
    case cancelledBeforeSend
    case fieldUnavailable
    case cancelledAfterSend
    case failed(String)

    public var wasIssued: Bool {
        switch self {
        case .sent, .sentWithCleanupFailure, .cancelledAfterSend:
            true
        case .cancelledBeforeSend, .fieldUnavailable, .failed:
            false
        }
    }

    public var message: String {
        switch self {
        case .sent:
            L("已发送粘贴")
        case .sentWithCleanupFailure(let message), .failed(let message):
            message
        case .fieldUnavailable:
            L("无法检查输入框，请稍后重试或手动复制")
        case .cancelledBeforeSend:
            L("已取消，未发送粘贴")
        case .cancelledAfterSend:
            L("取消发生在粘贴发送后，剪贴板清理已完成")
        }
    }
}

struct PasteboardSnapshot: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let types: [String: Data]
    }

    let items: [Item]
    let changeCount: Int
}

struct PasteboardMutationError: Error {
    let ownedChangeCount: Int
}

enum PasteboardRestoreResult: Equatable {
    case restored
    case skippedOwnershipLost
    case failed
}

enum FocusedFieldSafety: Equatable {
    case ordinary, secure, unsupported, unavailable, applicationPasteCommand

    var failure: PasteOutcome? {
        switch self {
        case .ordinary, .unsupported, .applicationPasteCommand: nil
        case .secure: .failed(L("安全输入框不允许自动粘贴"))
        case .unavailable: .fieldUnavailable
        }
    }
}

struct RemotePasteWindow {
    let token: UUID?
    let deviceName: String?
}

@MainActor
protocol PasteEnvironment: AnyObject {
    func captureTarget() -> PasteTarget?
    func remoteWindow(for target: PasteTarget, candidates: [String]) -> RemotePasteWindow?
    func remoteDeviceName(for target: PasteTarget, candidates: [String]) -> String?
    var accessibilityGranted: Bool { get }
    func requestAccessibility() -> Bool
    func isTargetValid(_ target: PasteTarget) -> Bool
    func activateAndConfirm(_ target: PasteTarget, timeout: Duration) async -> Bool
    func focusedFieldSafety(for target: PasteTarget) -> FocusedFieldSafety
    func pasteboardSnapshot() throws -> PasteboardSnapshot
    func writePlainText(_ text: String, transient: Bool) throws -> Int
    func currentPasteboardChangeCount() -> Int
    func restorePasteboard(_ snapshot: PasteboardSnapshot, expectedChangeCount: Int) -> PasteboardRestoreResult
    func areCommandModifiersReleased() -> Bool
    func postPaste(to target: PasteTarget, usingControl: Bool, expectedChangeCount: Int) -> Bool
    func performApplicationPaste(to target: PasteTarget, expectedChangeCount: Int) -> Bool
    func delay(for duration: Duration) async
    func delayIgnoringCancellation(for duration: Duration) async
}

extension PasteEnvironment {
    func remoteWindow(for target: PasteTarget, candidates: [String]) -> RemotePasteWindow? {
        RemotePasteWindow(token: nil, deviceName: remoteDeviceName(for: target, candidates: candidates))
    }

    func remoteDeviceName(for target: PasteTarget, candidates: [String]) -> String? { nil }
}

public enum RemoteDeviceProfiles {
    public static func names(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    public static func make(mac: String, windows: String) -> [String: Bool] {
        let macNames = Set(names(mac)), windowsNames = Set(names(windows))
        // A name assigned to both systems is ambiguous and must not be guessed.
        var result: [String: Bool] = [:]
        for name in macNames.subtracting(windowsNames) { result[name] = false }
        for name in windowsNames.subtracting(macNames) { result[name] = true }
        return result
    }

    static func match(labels: [String], candidates: [String]) -> String? {
        let labels = Set(labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let matches = Set(candidates).intersection(labels)
        return matches.count == 1 ? matches.first : nil
    }
}

@MainActor
protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    var pasteboardItems: [NSPasteboardItem]? { get }
    var types: [NSPasteboard.PasteboardType] { get }
    @discardableResult func clearContents() -> Int
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool
}

@MainActor
private final class SystemPasteboardAccess: PasteboardAccess {
    private let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }
    var changeCount: Int { pasteboard.changeCount }
    var pasteboardItems: [NSPasteboardItem]? { pasteboard.pasteboardItems }
    var types: [NSPasteboard.PasteboardType] { pasteboard.types ?? [] }
    func clearContents() -> Int { pasteboard.clearContents() }
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        pasteboard.setString(string, forType: dataType)
    }
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool { pasteboard.writeObjects(objects) }
}

@MainActor
public final class PasteCoordinator {
    private let environment: any PasteEnvironment
    private var attemptedSessions: Set<UUID> = []
    private var activeTransactionID: UUID?
    private var cancellationRequested = false
    private var pendingCleanup: Task<Void, Never>?
    private var cleanupFailureHandler: (@MainActor (UUID) -> Void)?
    private var remoteTiming: RemotePasteTiming = .stable
    private var remoteApplications: [RemoteApplicationProfile] = []
    private var legacyRemoteEnabled = true
    private var uuWindowsPaste = false
    private var remoteDevices: [String: Bool] = [:]

    public func setRemotePasteTiming(_ timing: RemotePasteTiming) { remoteTiming = timing }
    public func setRemoteApplications(_ profiles: [RemoteApplicationProfile]) { remoteApplications = profiles; legacyRemoteEnabled = false }
    public func setUUWindowsPaste(_ enabled: Bool) { uuWindowsPaste = enabled }
    public func setRemoteDevices(_ devices: [String: Bool]) { remoteDevices = devices }
    public func setCleanupFailureHandler(_ handler: @escaping @MainActor (UUID) -> Void) {
        cleanupFailureHandler = handler
    }
    public func finishPendingCleanup() async { await pendingCleanup?.value }

    public convenience init() {
        self.init(environment: AppKitPasteEnvironment())
    }

    init(environment: any PasteEnvironment) {
        self.environment = environment
    }

    public func captureTarget() -> PasteTarget? {
        guard let target = environment.captureTarget() else { return nil }
        let profile = remoteApplications.first { $0.bundleID == target.bundleID }
        guard profile != nil || (legacyRemoteEnabled && target.bundleID == "com.netease.uuremote") else { return target }
        let window = environment.remoteWindow(for: target, candidates: Array(remoteDevices.keys))
        let device = window?.deviceName
        let name = device.map { "\(target.name) · \($0)" } ?? target.name
        var remote = PasteTarget(pid: target.pid, bundleID: target.bundleID, name: name,
                                 remoteDeviceName: device, remoteUsesControl: device.flatMap { remoteDevices[$0] } ?? profile?.usesControl ?? uuWindowsPaste)
        remote.remoteWindowToken = window?.token
        return remote
    }

    private func remoteTargetMatches(_ target: PasteTarget, isRemote: Bool) -> Bool {
        guard isRemote || target.remoteDeviceName != nil else { return true }
        guard let window = environment.remoteWindow(for: target, candidates: Array(remoteDevices.keys)) else { return false }
        return window.token == target.remoteWindowToken && window.deviceName == target.remoteDeviceName
    }

    public var accessibilityGranted: Bool {
        environment.accessibilityGranted
    }

    @discardableResult
    public func requestAccessibility() -> Bool {
        environment.requestAccessibility()
    }

    public func cancel() {
        guard activeTransactionID != nil else { return }
        cancellationRequested = true
    }

    public func paste(text: String, to target: PasteTarget, sessionID: UUID) async -> PasteOutcome {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed(L("没有可粘贴的文字"))
        }
        guard !attemptedSessions.contains(sessionID) else {
            return .failed(L("该会话已尝试粘贴"))
        }
        guard activeTransactionID == nil else {
            return .failed(L("已有粘贴事务正在进行"))
        }
        attemptedSessions.insert(sessionID)
        let transactionID = UUID()
        activeTransactionID = transactionID
        cancellationRequested = false
        defer {
            if activeTransactionID == transactionID {
                activeTransactionID = nil
                cancellationRequested = false
            }
        }

        // A subsequent paste must not snapshot the previous dictation or replace
        // its clipboard before the remote computer has had time to consume it.
        await finishPendingCleanup()
        guard !cancellationRequested else { return .cancelledBeforeSend }
        guard environment.accessibilityGranted else {
            return .failed(L("需要辅助功能权限"))
        }
        guard environment.isTargetValid(target),
              await environment.activateAndConfirm(target, timeout: .milliseconds(600)) else {
            return .failed(L("无法确认粘贴目标"))
        }
        let isRemote = (legacyRemoteEnabled && target.bundleID == "com.netease.uuremote") || target.remoteUsesControl != nil
            || remoteApplications.contains(where: { $0.bundleID == target.bundleID })
        guard remoteTargetMatches(target, isRemote: isRemote) else { return .failed(L("远程设备已切换或无法识别，请回到原设备重试")) }
        if let failure = environment.focusedFieldSafety(for: target).failure {
            return failure
        }
        guard !cancellationRequested else {
            return .cancelledBeforeSend
        }

        let snapshot: PasteboardSnapshot
        do {
            snapshot = try environment.pasteboardSnapshot()
        } catch {
            return .failed(L("无法完整读取剪贴板"))
        }

        guard remoteTargetMatches(target, isRemote: isRemote) else {
            return .failed(L("远程设备已切换或无法识别，请回到原设备重试"))
        }
        if isRemote, let failure = environment.focusedFieldSafety(for: target).failure {
            return failure
        }
        let ownedChangeCount: Int
        do {
            guard environment.currentPasteboardChangeCount() == snapshot.changeCount else {
                return .failed(L("剪贴板已被其他操作修改"))
            }
            ownedChangeCount = try environment.writePlainText(text, transient: !isRemote)
        } catch {
            guard let mutation = error as? PasteboardMutationError else {
                return .failed(L("无法写入剪贴板"))
            }
            switch environment.restorePasteboard(snapshot, expectedChangeCount: mutation.ownedChangeCount) {
            case .restored, .skippedOwnershipLost:
                return .failed(L("无法写入剪贴板"))
            case .failed:
                return .failed(L("无法写入剪贴板，且原剪贴板恢复失败"))
            }
        }

        // Remote clients synchronize the clipboard asynchronously; restoring it too soon can
        // make the remote computer paste the previous contents instead.
        // Local pasteboard writes are synchronous. Yield for cancellation without
        // adding a timer; only remote clipboard synchronization needs a delay.
        await environment.delay(for: isRemote ? remoteTiming.delay : .zero)

        if cancellationRequested {
            return cleanupBeforeSend(snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard await environment.activateAndConfirm(target, timeout: .milliseconds(600)) else {
            return failBeforeSend(.failed(L("无法确认粘贴目标")), snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        if let failure = environment.focusedFieldSafety(for: target).failure {
            return failBeforeSend(failure, snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard await waitForModifierRelease() else {
            return failBeforeSend(.failed(L("修饰键未释放")), snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard await environment.activateAndConfirm(target, timeout: .milliseconds(600)) else {
            return failBeforeSend(.failed(L("无法再次确认粘贴目标")), snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        let finalField = environment.focusedFieldSafety(for: target)
        if let failure = finalField.failure {
            return failBeforeSend(failure, snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard environment.accessibilityGranted else {
            return failBeforeSend(.failed(L("辅助功能权限已失效")), snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard !cancellationRequested else {
            return cleanupBeforeSend(snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard remoteTargetMatches(target, isRemote: isRemote) else {
            return failBeforeSend(.failed(L("远程设备已切换或无法识别，请回到原设备重试")), snapshot: snapshot, ownedChangeCount: ownedChangeCount)
        }
        guard environment.currentPasteboardChangeCount() == ownedChangeCount else {
            return .failed(L("剪贴板已被其他操作修改"))
        }
        if finalField == .applicationPasteCommand {
            guard !isRemote, environment.performApplicationPaste(to: target, expectedChangeCount: ownedChangeCount) else {
                return failBeforeSend(.fieldUnavailable, snapshot: snapshot, ownedChangeCount: ownedChangeCount)
            }
        } else {
            let usingControl = isRemote && (target.remoteUsesControl
                ?? remoteApplications.first(where: { $0.bundleID == target.bundleID })?.usesControl
                ?? (target.bundleID == "com.netease.uuremote" && uuWindowsPaste))
            guard environment.postPaste(to: target, usingControl: usingControl, expectedChangeCount: ownedChangeCount) else {
                return failBeforeSend(.failed(L("无法发送粘贴按键")), snapshot: snapshot, ownedChangeCount: ownedChangeCount)
            }
        }

        // A successful key dispatch completes the visible operation. Clipboard retention
        // remains serialized in the background for local and remote applications alike.
        let cleanupDelay: Duration = isRemote ? .seconds(3) : .milliseconds(1_200)
        pendingCleanup = Task { @MainActor in
            await environment.delayIgnoringCancellation(for: cleanupDelay)
            if environment.currentPasteboardChangeCount() == ownedChangeCount,
               environment.restorePasteboard(snapshot, expectedChangeCount: ownedChangeCount) == .failed {
                cleanupFailureHandler?(sessionID)
            }
            pendingCleanup = nil
        }
        return .sent
    }

    private func waitForModifierRelease() async -> Bool {
        for attempt in 0..<12 {
            if environment.areCommandModifiersReleased() { return true }
            if attempt < 11 { await environment.delay(for: .milliseconds(50)) }
        }
        return false
    }

    private func cleanupBeforeSend(
        snapshot: PasteboardSnapshot,
        ownedChangeCount: Int
    ) -> PasteOutcome {
        if environment.currentPasteboardChangeCount() == ownedChangeCount,
           environment.restorePasteboard(snapshot, expectedChangeCount: ownedChangeCount) == .failed {
            return .failed(L("已取消粘贴，但剪贴板恢复失败"))
        }
        return .cancelledBeforeSend
    }

    private func failBeforeSend(
        _ failure: PasteOutcome,
        snapshot: PasteboardSnapshot,
        ownedChangeCount: Int
    ) -> PasteOutcome {
        if environment.currentPasteboardChangeCount() == ownedChangeCount,
           environment.restorePasteboard(snapshot, expectedChangeCount: ownedChangeCount) == .failed {
            return .failed(L("\(failure.message)，且剪贴板恢复失败"))
        }
        return failure
    }
}

@MainActor
final class AppKitPasteEnvironment: PasteEnvironment {
    private enum ClipboardError: Error { case changedDuringRead, unreadableType }
    private var weChatCommand: WeChatPasteCommand?
    private var lastRemoteWindow: (element: AXUIElement, titleHash: Int?, token: UUID)?
    private let pasteboard: any PasteboardAccess

    init(pasteboard: any PasteboardAccess = SystemPasteboardAccess()) {
        self.pasteboard = pasteboard
    }

    func captureTarget() -> PasteTarget? {
        guard let application = NSWorkspace.shared.frontmostApplication,
              !application.isTerminated,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundleID = application.bundleIdentifier else {
            return nil
        }
        var target = PasteTarget(
            pid: application.processIdentifier,
            bundleID: bundleID,
            name: application.localizedName ?? bundleID
        )
        if bundleID == WeChatPasteCommand.bundleID {
            weChatCommand = WeChatPasteCommand(application: application)
            target.weChatWindowToken = weChatCommand?.token
        }
        return target
    }

    func remoteDeviceName(for target: PasteTarget, candidates: [String]) -> String? {
        remoteWindow(for: target, candidates: candidates)?.deviceName
    }

    func remoteWindow(for target: PasteTarget, candidates: [String]) -> RemotePasteWindow? {
        let application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, 0.05)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = unsafeDowncast(value, to: AXUIElement.self)
        // Never walk remote content on the shortcut path. Device overrides require a window title match.
        AXUIElementSetMessagingTimeout(window, 0.05)
        var rawTitle: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &rawTitle)
        let title = rawTitle as? String
        guard (result == .success && title != nil) || result == .attributeUnsupported || result == .noValue else { return nil }

        // Distinguish same-titled windows and clients that reuse one window across sessions.
        let token: UUID
        if let previous = lastRemoteWindow, CFEqual(previous.element, window), previous.titleHash == title?.hashValue {
            token = previous.token
        } else {
            token = UUID()
            lastRemoteWindow = (window, title?.hashValue, token)
        }
        return RemotePasteWindow(token: token, deviceName: title.flatMap { RemoteDeviceProfiles.match(labels: [$0], candidates: candidates) })
    }

    var accessibilityGranted: Bool { AXIsProcessTrusted() }

    func requestAccessibility() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func isTargetValid(_ target: PasteTarget) -> Bool {
        guard target.pid != ProcessInfo.processInfo.processIdentifier else { return false }
        guard let application = NSRunningApplication(processIdentifier: target.pid) else { return false }
        return !application.isTerminated && application.bundleIdentifier == target.bundleID
    }

    func activateAndConfirm(_ target: PasteTarget, timeout: Duration) async -> Bool {
        guard isTargetValid(target),
              let application = NSRunningApplication(processIdentifier: target.pid) else { return false }
        if matchesFrontmost(target) { return true }
        application.activate(options: [])
        for _ in 0..<12 {
            if matchesFrontmost(target) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return matchesFrontmost(target)
    }

    func focusedFieldSafety(for target: PasteTarget) -> FocusedFieldSafety {
        if IsSecureEventInputEnabled() { return .secure }
        if target.weChatWindowToken != nil {
            guard weChatCommand?.matches(target) == true else { return .unavailable }
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        var focused: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused)
        if result == .cannotComplete || result == .noValue {
            guard matchesFrontmost(target) else { return .unavailable }
            if IsSecureEventInputEnabled() { return .secure }
            let app = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            let appResult = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
            if appResult == .noValue, target.weChatWindowToken != nil { return .applicationPasteCommand }
            guard appResult == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unavailable }
            let element = unsafeDowncast(focused, to: AXUIElement.self)
            guard Self.ownerPID(of: element) == target.pid else { return .unavailable }
            var role: CFTypeRef?
            AXUIElementSetMessagingTimeout(element, 0.1)
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else { return .unavailable }
            return Self.appScopedSafety(role: role as? String, subrole: subroleSafety(element))
        }
        guard result == .success else { return Self.classifyFieldQueryFailure(result) }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unavailable }
        let element = unsafeDowncast(focused, to: AXUIElement.self)
        return Self.systemScopedSafety(for: target, focusedPID: Self.ownerPID(of: element)) { subroleSafety(element) }
    }

    private static func ownerPID(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    static func systemScopedSafety(
        for target: PasteTarget, focusedPID: pid_t?, subrole: () -> FocusedFieldSafety
    ) -> FocusedFieldSafety {
        guard focusedPID == target.pid else { return .unavailable }
        return subrole()
    }

    private func subroleSafety(_ element: AXUIElement) -> FocusedFieldSafety {
        AXUIElementSetMessagingTimeout(element, 0.1)
        var subrole: CFTypeRef?
        let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        guard subroleResult == .success else {
            return Self.classifyFieldQueryFailure(subroleResult, queryingSubrole: true)
        }
        guard let value = subrole as? String else { return .unavailable }
        return value == "AXSecureTextField" ? .secure : .ordinary
    }

    static func appScopedSafety(role: String?, subrole: FocusedFieldSafety) -> FocusedFieldSafety {
        if subrole == .secure { return .secure }
        // NSTextView can expose a focused AXTextArea without implementing AXSubrole.
        if role == kAXTextAreaRole && subrole == .unsupported { return .ordinary }
        guard subrole == .ordinary, role == kAXTextFieldRole || role == kAXTextAreaRole else { return .unavailable }
        return .ordinary
    }

    static func classifyFieldQueryFailure(_ result: AXError, queryingSubrole: Bool = false) -> FocusedFieldSafety {
        switch result {
        // Some clients expose no subrole. Preserve that compatibility without
        // treating a timeout, disabled API or vanished element as a successful check.
        case .attributeUnsupported, .notImplemented: .unsupported
        case .noValue where queryingSubrole: .unsupported
        default: .unavailable
        }
    }

    func pasteboardSnapshot() throws -> PasteboardSnapshot {
        let before = pasteboard.changeCount
        guard let sourceItems = pasteboard.pasteboardItems else {
            guard pasteboard.types.isEmpty else { throw ClipboardError.unreadableType }
            guard pasteboard.changeCount == before else { throw ClipboardError.changedDuringRead }
            return PasteboardSnapshot(items: [], changeCount: before)
        }
        let items = try sourceItems.map { item in
            var values: [String: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else { throw ClipboardError.unreadableType }
                values[type.rawValue] = Data(data)
            }
            return PasteboardSnapshot.Item(types: values)
        }
        guard pasteboard.changeCount == before else { throw ClipboardError.changedDuringRead }
        return PasteboardSnapshot(items: items, changeCount: before)
    }

    func writePlainText(_ text: String, transient: Bool) throws -> Int {
        let item = NSPasteboardItem()
        if transient {
            guard item.setString(text, forType: .string),
                  item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else {
                throw ClipboardError.unreadableType
            }
        }
        let ownedChangeCount = pasteboard.clearContents()
        let written = transient ? pasteboard.writeObjects([item]) : pasteboard.setString(text, forType: .string)
        guard written, pasteboard.changeCount == ownedChangeCount else {
            throw PasteboardMutationError(ownedChangeCount: ownedChangeCount)
        }
        return ownedChangeCount
    }

    func currentPasteboardChangeCount() -> Int { pasteboard.changeCount }

    func restorePasteboard(
        _ snapshot: PasteboardSnapshot,
        expectedChangeCount: Int
    ) -> PasteboardRestoreResult {
        var objects: [NSPasteboardItem] = []
        for saved in snapshot.items {
            let item = NSPasteboardItem()
            for (rawType, data) in saved.types {
                guard item.setData(data, forType: NSPasteboard.PasteboardType(rawType)) else {
                    return .failed
                }
            }
            objects.append(item)
        }
        guard pasteboard.changeCount == expectedChangeCount else { return .skippedOwnershipLost }
        let restoreChangeCount = pasteboard.clearContents()
        let didWrite = objects.isEmpty || pasteboard.writeObjects(objects)
        guard pasteboard.changeCount == restoreChangeCount else { return .skippedOwnershipLost }
        return didWrite ? .restored : .failed
    }

    func areCommandModifiersReleased() -> Bool {
        let held = CGEventSource.flagsState(.combinedSessionState)
        let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskControl]
        return held.intersection(relevant).isEmpty
    }

    static func pasteEvents(usingControl: Bool) -> [CGEvent]? {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { return nil }
        down.flags = usingControl ? .maskControl : .maskCommand
        up.flags = down.flags
        return [down, up]
    }

    func performApplicationPaste(to target: PasteTarget, expectedChangeCount: Int) -> Bool {
        weChatCommand?.perform(for: target, whileOwningClipboard: { pasteboard.changeCount == expectedChangeCount }) == true
    }

    func postPaste(to target: PasteTarget, usingControl: Bool, expectedChangeCount: Int) -> Bool {
        guard let events = Self.pasteEvents(usingControl: usingControl) else { return false }
        return Self.dispatchPaste(events, frontmost: matchesFrontmost(target), secureInput: IsSecureEventInputEnabled(),
                                  ownsClipboard: pasteboard.changeCount == expectedChangeCount) {
            $0.post(tap: .cghidEventTap)
        }
    }

    static func dispatchPaste(
        _ events: [CGEvent], frontmost: Bool, secureInput: Bool, ownsClipboard: Bool, post: (CGEvent) -> Void
    ) -> Bool {
        guard frontmost, !secureInput, ownsClipboard else { return false }
        for event in events { post(event) }
        return true
    }

    func delay(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    func delayIgnoringCancellation(for duration: Duration) async {
        await Task.detached {
            try? await Task.sleep(for: duration)
        }.value
    }

    private func matchesFrontmost(_ target: PasteTarget) -> Bool {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return false }
        return !frontmost.isTerminated
            && frontmost.processIdentifier == target.pid
            && frontmost.bundleIdentifier == target.bundleID
    }
}
