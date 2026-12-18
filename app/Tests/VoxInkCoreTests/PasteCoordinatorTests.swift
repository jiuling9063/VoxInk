import AppKit
import Foundation
import Testing
@testable import VoxInkCore

@MainActor
private final class FakePasteEnvironment: PasteEnvironment {
    var targetIsValid = true
    var focused = true
    var secure = false
    var fieldSafety: FocusedFieldSafety?
    var fieldQueryCount = 0
    var onFieldQuery: ((Int) -> Void)?
    var accessibility = true
    var modifiersReleased = true
    var snapshotResult: Result<PasteboardSnapshot, Error> = .success(.init(items: [], changeCount: 2))
    var writeResult: Result<Int, Error> = .success(2)
    var changeCount = 2
    var restoreSucceeds = true
    var applicationPasteCount = 0
    var applicationPasteEnabled = true
    var postedPasteCount = 0
    var postedTarget: PasteTarget?
    var postedUsingControl = false
    var restored: PasteboardSnapshot?
    var delays: [Duration] = []
    var cleanupDelays: [Duration] = []
    var onDelay: ((Int) -> Void)?
    var onCleanupDelay: (() -> Void)?
    var beforeRestore: (() -> Void)?
    var afterWriteFailureChangeCount: Int?
    var pauseCleanup = false
    var cleanupContinuation: CheckedContinuation<Void, Never>?
    var snapshotCount = 0
    var onSnapshot: (() -> Void)?

    var capturedTarget: PasteTarget?
    var currentWindow: UUID?
    var currentDevice: String?
    var onDeviceQuery: (() -> Void)?
    func captureTarget() -> PasteTarget? { capturedTarget }
    func remoteWindow(for target: PasteTarget, candidates: [String]) -> RemotePasteWindow? {
        RemotePasteWindow(token: currentWindow, deviceName: remoteDeviceName(for: target, candidates: candidates))
    }
    func remoteDeviceName(for target: PasteTarget, candidates: [String]) -> String? {
        onDeviceQuery?()
        return currentDevice.flatMap { candidates.contains($0) ? $0 : nil }
    }
    var accessibilityGranted: Bool { accessibility }
    func requestAccessibility() -> Bool { accessibility }
    func isTargetValid(_ target: PasteTarget) -> Bool { targetIsValid }
    func activateAndConfirm(_ target: PasteTarget, timeout: Duration) async -> Bool { focused }
    func focusedFieldSafety(for target: PasteTarget) -> FocusedFieldSafety {
        fieldQueryCount += 1
        onFieldQuery?(fieldQueryCount)
        return fieldSafety ?? (secure ? .secure : .ordinary)
    }
    func pasteboardSnapshot() throws -> PasteboardSnapshot {
        snapshotCount += 1
        onSnapshot?()
        return try snapshotResult.get()
    }
    var transient: Bool?
    func writePlainText(_ text: String, transient: Bool) throws -> Int {
        self.transient = transient
        do {
            let version = try writeResult.get()
            changeCount = version
            return version
        } catch {
            if let afterWriteFailureChangeCount { changeCount = afterWriteFailureChangeCount }
            throw error
        }
    }
    func currentPasteboardChangeCount() -> Int { changeCount }
    func restorePasteboard(_ snapshot: PasteboardSnapshot, expectedChangeCount: Int) -> PasteboardRestoreResult {
        beforeRestore?()
        guard changeCount == expectedChangeCount else { return .skippedOwnershipLost }
        restored = snapshot
        return restoreSucceeds ? .restored : .failed
    }
    func areCommandModifiersReleased() -> Bool { modifiersReleased }
    func performApplicationPaste(to target: PasteTarget, expectedChangeCount: Int) -> Bool {
        guard applicationPasteEnabled, changeCount == expectedChangeCount else { return false }
        applicationPasteCount += 1
        return true
    }
    func postPaste(to target: PasteTarget, usingControl: Bool, expectedChangeCount: Int) -> Bool {
        #expect(expectedChangeCount == changeCount)
        postedPasteCount += 1
        postedTarget = target
        postedUsingControl = usingControl
        return true
    }
    func delay(for duration: Duration) async {
        delays.append(duration)
        onDelay?(delays.count)
    }
    func delayIgnoringCancellation(for duration: Duration) async {
        cleanupDelays.append(duration)
        onCleanupDelay?()
        if pauseCleanup { await withCheckedContinuation { cleanupContinuation = $0 } }
    }
}

@Test @MainActor func transientMarkerIsOnlyRequestedForLocalPaste() async {
    for remote in [false, true] {
        let environment = FakePasteEnvironment()
        let coordinator = PasteCoordinator(environment: environment)
        coordinator.setRemoteApplications(remote ? [.init(bundleID: target.bundleID, name: target.name)] : [])
        #expect(await coordinator.paste(text: "sample", to: target, sessionID: UUID()) == .sent)
        #expect(environment.transient == !remote)
        await coordinator.finishPendingCleanup()
    }
}

private struct FakeError: Error {}

@Test @MainActor func nativeApplicationPasteIssuesOneCommandAndNeverRetriesWithKeys() async {
    for enabled in [true, false] {
        let environment = FakePasteEnvironment()
        environment.applicationPasteEnabled = enabled
        environment.fieldSafety = .applicationPasteCommand
        let coordinator = PasteCoordinator(environment: environment)
        let result = await coordinator.paste(text: "draft", to: target, sessionID: UUID())
        await coordinator.finishPendingCleanup()
        #expect(result == (enabled ? .sent : .fieldUnavailable))
        #expect(environment.applicationPasteCount == (enabled ? 1 : 0))
        #expect(environment.postedPasteCount == 0)
        #expect(environment.restored != nil)
    }
}

@Test @MainActor func lostWindowOrSecureInputBlocksPendingApplicationPaste() async {
    for safety in [FocusedFieldSafety.unavailable, .secure] {
        let environment = FakePasteEnvironment()
        environment.fieldSafety = .applicationPasteCommand
        environment.onFieldQuery = { check in if check == 3 { environment.fieldSafety = safety } }
        let coordinator = PasteCoordinator(environment: environment)
        let result = await coordinator.paste(text: "draft", to: target, sessionID: UUID())
        #expect(!result.wasIssued)
        #expect(environment.applicationPasteCount == 0 && environment.postedPasteCount == 0)
        #expect(environment.restored != nil)
    }
}

@Test @MainActor func failedFieldQueriesNeverIssuePaste() async {
    for failedCheck in 1...3 {
        let environment = FakePasteEnvironment()
        environment.onFieldQuery = { check in
            if check == failedCheck { environment.fieldSafety = .unavailable }
        }
        let coordinator = PasteCoordinator(environment: environment)
        let result = await coordinator.paste(text: "test", to: target, sessionID: UUID())
        #expect(result == .fieldUnavailable)
        #expect(environment.postedPasteCount == 0)
        #expect(environment.snapshotCount == (failedCheck == 1 ? 0 : 1))
        #expect((environment.restored != nil) == (failedCheck > 1))
    }
}

@Test @MainActor func unsupportedRemoteFieldRetainsExplicitPasteCompatibility() async {
    let environment = FakePasteEnvironment()
    environment.fieldSafety = .unsupported
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteApplications([.init(bundleID: target.bundleID, name: target.name, usesControl: true)])
    #expect(await coordinator.paste(text: "test", to: target, sessionID: UUID()) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.postedUsingControl)
    #expect(environment.postedPasteCount == 1)
}

@Test @MainActor func failedFieldQueryDoesNotRestoreOverNewClipboard() async {
    let environment = FakePasteEnvironment()
    environment.onFieldQuery = { check in
        if check == 2 { environment.fieldSafety = .unavailable; environment.changeCount = 99 }
    }
    let coordinator = PasteCoordinator(environment: environment)
    #expect(!(await coordinator.paste(text: "test", to: target, sessionID: UUID())).wasIssued)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
    #expect(environment.changeCount == 99)
}

@Test @MainActor func fieldQueryErrorsDistinguishUnsupportedFromUnavailable() {
    for result: AXError in [.cannotComplete, .apiDisabled, .invalidUIElement, .failure, .noValue] {
        #expect(AppKitPasteEnvironment.classifyFieldQueryFailure(result) == .unavailable)
    }
    for result: AXError in [.attributeUnsupported, .notImplemented] {
        #expect(AppKitPasteEnvironment.classifyFieldQueryFailure(result) == .unsupported)
    }
    #expect(AppKitPasteEnvironment.classifyFieldQueryFailure(.noValue, queryingSubrole: true) == .unsupported)
    #expect(AppKitPasteEnvironment.classifyFieldQueryFailure(.cannotComplete, queryingSubrole: true) == .unavailable)
}

@Test @MainActor func systemFocusMustBelongToPasteTargetBeforeInspectingSubrole() {
    for pid in [target.pid + 1, nil] {
        var inspected = false
        let safety = AppKitPasteEnvironment.systemScopedSafety(for: target, focusedPID: pid) {
            inspected = true
            return .ordinary
        }
        #expect(safety == .unavailable)
        #expect(!inspected)
    }
    for subrole in [FocusedFieldSafety.ordinary, .unsupported, .secure] {
        #expect(AppKitPasteEnvironment.systemScopedSafety(for: target, focusedPID: target.pid) { subrole } == subrole)
    }
}

@Test @MainActor func appScopedFallbackRequiresAnInspectableTextControl() {
    #expect(AppKitPasteEnvironment.appScopedSafety(role: kAXTextAreaRole, subrole: .ordinary) == .ordinary)
    #expect(AppKitPasteEnvironment.appScopedSafety(role: kAXTextAreaRole, subrole: .unsupported) == .ordinary)
    #expect(AppKitPasteEnvironment.appScopedSafety(role: kAXTextAreaRole, subrole: .unavailable) == .unavailable)
    #expect(AppKitPasteEnvironment.appScopedSafety(role: kAXTextFieldRole, subrole: .secure) == .secure)
    #expect(AppKitPasteEnvironment.appScopedSafety(role: kAXWindowRole, subrole: .ordinary) == .unavailable)
    #expect(AppKitPasteEnvironment.appScopedSafety(role: kAXTextFieldRole, subrole: .unsupported) == .unavailable)
    #expect(AppKitPasteEnvironment.appScopedSafety(role: nil, subrole: .ordinary) == .unavailable)
}

@Test func remoteProfilesMatchExactlyAndRejectAmbiguity() {
    let profiles = RemoteDeviceProfiles.make(mac: " Mini ， Shared,Mini", windows: "PC\nShared")
    #expect(profiles == ["Mini": false, "PC": true])
    #expect(RemoteDeviceProfiles.match(labels: [" Mini "], candidates: Array(profiles.keys)) == "Mini")
    #expect(RemoteDeviceProfiles.match(labels: ["Mini", "PC"], candidates: Array(profiles.keys)) == nil)
    #expect(RemoteDeviceProfiles.match(labels: ["Mini 2"], candidates: Array(profiles.keys)) == nil)
}

@Test @MainActor func remoteDeviceSelectsPasteAndFreezesFallbackAtCapture() async throws {
    for device in ["Mini", "PC", "Unknown"] {
        let environment = FakePasteEnvironment()
        environment.capturedTarget = .init(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
        environment.currentDevice = device
        let coordinator = PasteCoordinator(environment: environment)
        coordinator.setRemoteDevices(["Mini": false, "PC": true])
        let captured = try #require(coordinator.captureTarget())
        coordinator.setUUWindowsPaste(true)
        #expect(await coordinator.paste(text: "test", to: captured, sessionID: UUID()) == .sent)
        await coordinator.finishPendingCleanup()
        #expect(environment.postedUsingControl == (device == "PC"))
    }
}

@Test(arguments: RemotePasteSystem.allCases)
@MainActor func anonymousUUWindowUsesChosenSystemAndNamedDeviceOverridesIt(system: RemotePasteSystem) async throws {
    let client = RemoteApplicationProfile.uuBundleID
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: client, name: "UU")
    let coordinator = PasteCoordinator(environment: environment)
    var profile = RemoteApplicationProfile(bundleID: client, name: "UU")
    profile.defaultSystem = system
    coordinator.setRemoteApplications([profile])
    coordinator.setRemoteDevices(["Mini": false, "PC": true])
    for device in ["", "Mini", "PC"] {
        environment.currentDevice = device
        let target = try #require(coordinator.captureTarget())
        #expect(target.remoteDeviceName == (device.isEmpty ? nil : device))
        let expectedControl = device.isEmpty ? system == .windowsLinux : device == "PC"
        #expect(target.remoteUsesControl == expectedControl)
        #expect(await coordinator.paste(text: "test", to: target, sessionID: UUID()) == .sent)
        #expect(environment.postedUsingControl == expectedControl)
        await coordinator.finishPendingCleanup()
    }
}

@Test(arguments: [false, true])
@MainActor func anonymousRemoteSwitchToNamedDeviceStopsPaste(duringSync: Bool) async throws {
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: "test.remote", name: "Remote")
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteApplications([.init(bundleID: "test.remote", name: "Remote")])
    coordinator.setRemoteDevices(["Mini": false])
    let captured = try #require(coordinator.captureTarget())
    #expect(captured.remoteDeviceName == nil)
    if duringSync {
        environment.onDelay = { [weak environment] _ in environment?.currentDevice = "Mini" }
    } else {
        environment.currentDevice = "Mini"
    }
    let result = await coordinator.paste(text: "test", to: captured, sessionID: UUID())
    #expect(result == .failed("远程设备已切换或无法识别，请回到原设备重试"))
    #expect(environment.postedPasteCount == 0)
    #expect(environment.snapshotCount == (duringSync ? 1 : 0))
    #expect((environment.transient != nil) == duringSync)
    #expect((environment.restored != nil) == duringSync)
}

@Test @MainActor func remoteSwitchDuringSnapshotDoesNotWriteClipboard() async throws {
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: RemoteApplicationProfile.uuBundleID, name: "UU")
    environment.currentDevice = "Mini"
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteDevices(["Mini": false, "PC": true])
    let captured = try #require(coordinator.captureTarget())
    environment.onSnapshot = { [weak environment] in environment?.currentDevice = "PC" }

    let result = await coordinator.paste(text: "test", to: captured, sessionID: UUID())
    #expect(result == .failed("远程设备已切换或无法识别，请回到原设备重试"))
    #expect(environment.transient == nil)
    #expect(environment.delays.isEmpty)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
}

@MainActor struct RemotePasteCoordinatorTests {
    @Test(arguments: [FocusedFieldSafety.secure, .unavailable])
    func unsafeFieldDuringSnapshotPreventsClipboardWrite(_ field: FocusedFieldSafety) async {
        let environment = FakePasteEnvironment()
        let coordinator = PasteCoordinator(environment: environment)
        coordinator.setRemoteApplications([.init(bundleID: target.bundleID, name: target.name)])
        environment.onSnapshot = { [weak environment] in environment?.fieldSafety = field }

        let result = await coordinator.paste(text: "test", to: target, sessionID: UUID())
        #expect(result == (field == .secure ? .failed("安全输入框不允许自动粘贴") : .fieldUnavailable))
        #expect(environment.transient == nil)
        #expect(environment.delays.isEmpty)
        #expect(environment.postedPasteCount == 0)
        #expect(environment.restored == nil)
    }

    enum SwitchTime: CaseIterable { case never, snapshot, sync }

    @Test(arguments: [false, true], SwitchTime.allCases)
    func unknownRemoteWindowsMustMatchAtWriteAndSend(configured: Bool, change: SwitchTime) async throws {
        let environment = FakePasteEnvironment()
        environment.capturedTarget = .init(pid: 43, bundleID: RemoteApplicationProfile.uuBundleID, name: "UU")
        environment.currentDevice = "Desk A"
        environment.currentWindow = UUID()
        let coordinator = PasteCoordinator(environment: environment)
        if configured { coordinator.setRemoteDevices(["Desk C": true]) }
        let captured = try #require(coordinator.captureTarget())
        #expect(captured.remoteDeviceName == nil)
        let switchWindow = { [weak environment] in
            environment?.currentWindow = UUID()
            environment?.currentDevice = "Desk B"
        }
        switch change {
        case .never: break
        case .snapshot: environment.onSnapshot = switchWindow
        case .sync: environment.onDelay = { _ in switchWindow() }
        }

        let result = await coordinator.paste(text: "test", to: captured, sessionID: UUID())
        await coordinator.finishPendingCleanup()
        #expect(result == (change == .never ? .sent : .failed("远程设备已切换或无法识别，请回到原设备重试")))
        #expect(environment.postedPasteCount == (change == .never ? 1 : 0))
        #expect((environment.transient != nil) == (change != .snapshot))
        #expect((environment.restored != nil) == (change != .snapshot))
    }
}

@Test @MainActor func copyDuringPrewriteRemoteDeviceCheckPreservesClipboard() async throws {
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: RemoteApplicationProfile.uuBundleID, name: "UU")
    environment.currentDevice = "PC"
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteDevices(["PC": true])
    let captured = try #require(coordinator.captureTarget())
    environment.onSnapshot = { [weak environment] in
        environment?.onDeviceQuery = { [weak environment] in environment?.changeCount = 99 }
    }

    let result = await coordinator.paste(text: "test", to: captured, sessionID: UUID())
    #expect(result == .failed("剪贴板已被其他操作修改"))
    #expect(environment.transient == nil)
    #expect(environment.delays.isEmpty)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
    #expect(environment.changeCount == 99)
}

@Test @MainActor func copyDuringFinalRemoteDeviceCheckPreventsPasteAndRestore() async throws {
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: RemoteApplicationProfile.uuBundleID, name: "UU")
    environment.currentDevice = "PC"
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteDevices(["PC": true])
    let captured = try #require(coordinator.captureTarget())
    environment.onDelay = { [weak environment] _ in
        environment?.onDeviceQuery = { [weak environment] in environment?.changeCount = 99 }
    }
    let result = await coordinator.paste(text: "test", to: captured, sessionID: UUID())
    #expect(result == .failed("剪贴板已被其他操作修改"))
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
    #expect(environment.changeCount == 99)
}

@Test @MainActor func remoteSwitchDuringSynchronizationDoesNotPaste() async throws {
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
    environment.currentDevice = "Mini"
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteDevices(["Mini": false, "PC": true])
    let captured = try #require(coordinator.captureTarget())
    environment.onDelay = { _ in environment.currentDevice = "PC" }
    let result = await coordinator.paste(text: "test", to: captured, sessionID: UUID())
    #expect(!result.wasIssued)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored != nil)
}

@Test @MainActor func losingDeviceBeforePasteDoesNotWriteClipboard() async throws {
    let environment = FakePasteEnvironment()
    environment.capturedTarget = .init(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
    environment.currentDevice = "Mini"
    let coordinator = PasteCoordinator(environment: environment)
    coordinator.setRemoteDevices(["Mini": false])
    let captured = try #require(coordinator.captureTarget())
    environment.currentDevice = nil
    #expect(!(await coordinator.paste(text: "test", to: captured, sessionID: UUID())).wasIssued)
    #expect(environment.snapshotCount == 0)
    #expect(environment.postedPasteCount == 0)
}

@MainActor
private final class RacingPasteboard: PasteboardAccess {
    var changeCount = 10
    var pasteboardItems: [NSPasteboardItem]? = []
    var types: [NSPasteboard.PasteboardType] = []
    var copyBetweenClearAndSet = false

    func clearContents() -> Int {
        changeCount += 1
        return changeCount
    }
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        if copyBetweenClearAndSet { changeCount += 1 }
        return true
    }
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        if copyBetweenClearAndSet { changeCount += 1 }
        return true
    }
}

private let target = PasteTarget(pid: 42, bundleID: "test.target", name: "Target")

@Test @MainActor
func pasteEventsUseOnlyTheSelectedModifier() throws {
    let events = try #require(AppKitPasteEnvironment.pasteEvents(usingControl: true))
    #expect(events.map(\.type) == [.keyDown, .keyUp])
    #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [9, 9])
    #expect(events.allSatisfy { $0.flags == .maskControl })
    let local = try #require(AppKitPasteEnvironment.pasteEvents(usingControl: false))
    #expect(local.map(\.type) == [.keyDown, .keyUp])
    #expect(local.allSatisfy { $0.flags == .maskCommand })
}

@Test @MainActor
func pasteDispatchRequiresFrontmostTargetAndSecureInputOff() throws {
    for usingControl in [false, true] {
        let events = try #require(AppKitPasteEnvironment.pasteEvents(usingControl: usingControl))
        for (frontmost, secureInput, ownsClipboard) in [(false, false, true), (true, true, true),
                                                       (true, false, false), (true, false, true)] {
            var posted: [CGEventType] = []
            let sent = AppKitPasteEnvironment.dispatchPaste(events, frontmost: frontmost, secureInput: secureInput,
                                                           ownsClipboard: ownsClipboard) {
                posted.append($0.type)
            }
            let allowed = frontmost && !secureInput && ownsClipboard
            #expect(sent == allowed)
            #expect(posted == (allowed ? [.keyDown, .keyUp] : []))
        }
    }
}

@Test @MainActor
func windowsPasteIsOptInAndOnlyAffectsUU() async {
    for enabled in [false, true] {
        for bundleID in ["com.netease.uuremote", "test.target"] {
            let environment = FakePasteEnvironment()
            let coordinator = PasteCoordinator(environment: environment)
            coordinator.setUUWindowsPaste(enabled)
            let destination = PasteTarget(pid: 43, bundleID: bundleID, name: "Target")
            #expect(await coordinator.paste(text: "test", to: destination, sessionID: UUID()) == .sent)
            await coordinator.finishPendingCleanup()
            #expect(environment.postedPasteCount == 1)
            #expect(environment.postedUsingControl == (enabled && bundleID == "com.netease.uuremote"))
        }
    }
}

@Test @MainActor
func uuRemoteAllowsClipboardSynchronizationBeforePasteAndRestore() async {
    let environment = FakePasteEnvironment()
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU远程")
    let coordinator = PasteCoordinator(environment: environment)
    environment.onDelay = { _ in #expect(environment.postedPasteCount == 0) }
    environment.onCleanupDelay = {
        #expect(environment.postedPasteCount == 1)
        #expect(environment.restored == nil)
    }
    #expect(await coordinator.paste(text: "remote", to: remote, sessionID: UUID()) == .sent)
    #expect(environment.postedTarget == remote)
    #expect(environment.restored == nil)
    await coordinator.finishPendingCleanup()
    #expect(environment.delays == [.seconds(2)])
    #expect(environment.cleanupDelays == [.seconds(3)])
    #expect(environment.restored != nil)
}

@Test @MainActor
func uuCleanupDoesNotBlockReturnAndPreservesNewCopy() async {
    let environment = FakePasteEnvironment()
    environment.pauseCleanup = true
    let coordinator = PasteCoordinator(environment: environment)
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
    #expect(await coordinator.paste(text: "first", to: remote, sessionID: UUID()) == .sent)
    while environment.cleanupContinuation == nil { await Task.yield() }
    #expect(environment.restored == nil)
    environment.changeCount += 1
    environment.cleanupContinuation?.resume()
    await coordinator.finishPendingCleanup()
    #expect(environment.restored == nil)
}

@Test @MainActor
func nextPasteWaitsForPreviousCleanupAndCanBeCancelled() async {
    let environment = FakePasteEnvironment()
    environment.pauseCleanup = true
    let coordinator = PasteCoordinator(environment: environment)
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
    #expect(await coordinator.paste(text: "first", to: remote, sessionID: UUID()) == .sent)
    while environment.cleanupContinuation == nil { await Task.yield() }
    let next = Task { await coordinator.paste(text: "second", to: target, sessionID: UUID()) }
    for _ in 0..<10 { await Task.yield() }
    #expect(environment.snapshotCount == 1)
    coordinator.cancel()
    environment.cleanupContinuation?.resume()
    #expect(await next.value == .cancelledBeforeSend)
    #expect(environment.postedPasteCount == 1)
    #expect(environment.restored != nil)
}

@Test @MainActor
func uuCleanupFailureIsReportedAfterPasteReturned() async {
    let environment = FakePasteEnvironment()
    environment.restoreSucceeds = false
    let coordinator = PasteCoordinator(environment: environment)
    let session = UUID()
    var failedSession: UUID?
    coordinator.setCleanupFailureHandler { failedSession = $0 }
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
    #expect(await coordinator.paste(text: "first", to: remote, sessionID: session) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(failedSession == session)
}

@Test @MainActor
func consecutiveRemotePastesRestoreOriginalBeforeTakingNextSnapshot() async {
    let environment = FakePasteEnvironment()
    environment.pauseCleanup = true
    let coordinator = PasteCoordinator(environment: environment)
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
    #expect(await coordinator.paste(text: "first", to: remote, sessionID: UUID()) == .sent)
    while environment.cleanupContinuation == nil { await Task.yield() }
    environment.onSnapshot = { #expect(environment.restored != nil) }
    let next = Task { await coordinator.paste(text: "second", to: remote, sessionID: UUID()) }
    for _ in 0..<10 { await Task.yield() }
    #expect(environment.snapshotCount == 1)
    environment.pauseCleanup = false
    environment.cleanupContinuation?.resume()
    #expect(await next.value == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.snapshotCount == 2)
    #expect(environment.postedPasteCount == 2)
}

@Test @MainActor
func remoteTimingOnlyChangesUUPaste() async {
    for timing in RemotePasteTiming.allCases {
        let environment = FakePasteEnvironment()
        let coordinator = PasteCoordinator(environment: environment)
        coordinator.setRemotePasteTiming(timing)
        let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU")
        #expect(await coordinator.paste(text: "first", to: remote, sessionID: UUID()) == .sent)
        await coordinator.finishPendingCleanup()
        #expect(environment.delays == [timing.delay])
        environment.delays = []
        #expect(await coordinator.paste(text: "next", to: target, sessionID: UUID()) == .sent)
        #expect(environment.delays == [.zero])
    }
}

@Test @MainActor
func localPasteHasNoSynchronizationWaitButKeepsClipboardRetention() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    #expect(await coordinator.paste(text: "local", to: target, sessionID: UUID()) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.delays == [.zero])
    #expect(environment.cleanupDelays == [.milliseconds(1_200)])
}

@Test @MainActor
func cancellingWhileUUSynchronizesDoesNotSendPaste() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    environment.onDelay = { _ in coordinator.cancel() }
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU远程")
    #expect(await coordinator.paste(text: "remote", to: remote, sessionID: UUID()) == .cancelledBeforeSend)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored != nil)
}

@Test @MainActor
func copyingDuringUUSynchronizationPreservesUserClipboard() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    environment.onDelay = { _ in environment.changeCount += 1 }
    let remote = PasteTarget(pid: 43, bundleID: "com.netease.uuremote", name: "UU远程")
    #expect(await coordinator.paste(text: "remote", to: remote, sessionID: UUID()) == .failed("剪贴板已被其他操作修改"))
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
}

@Test @MainActor
func restoresAllPasteboardItemsAndTypesAfterSend() async {
    let environment = FakePasteEnvironment()
    let snapshot = PasteboardSnapshot(items: [
        .init(types: ["public.utf8-plain-text": Data("first".utf8), "public.html": Data("<b>x</b>".utf8)]),
        .init(types: ["public.png": Data([0, 1, 2])])
    ], changeCount: 2)
    environment.snapshotResult = .success(snapshot)
    let coordinator = PasteCoordinator(environment: environment)

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.postedPasteCount == 1)
    #expect(environment.restored == snapshot)
}

@Test @MainActor
func userCopyBeforeKeyPreventsPasteAndDoesNotRestore() async {
    let environment = FakePasteEnvironment()
    environment.onDelay = { index in if index == 1 { environment.changeCount += 1 } }
    let coordinator = PasteCoordinator(environment: environment)

    let result = await coordinator.paste(text: "new", to: target, sessionID: UUID())
    #expect(result == .failed("剪贴板已被其他操作修改"))
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
}

@Test @MainActor
func userCopyAfterKeyKeepsNewClipboardAndStillReportsSent() async {
    let environment = FakePasteEnvironment()
    environment.onCleanupDelay = { environment.changeCount += 1 }
    let coordinator = PasteCoordinator(environment: environment)

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.postedPasteCount == 1)
    #expect(environment.restored == nil)
}

@Test @MainActor
func cancellationBeforeKeyStopsPostingAndCleansUp() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    environment.onDelay = { index in if index == 1 { coordinator.cancel() } }

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .cancelledBeforeSend)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored != nil)
}

@Test @MainActor
func cancellationAfterDispatchCannotRetractAndCleanupCompletes() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    environment.onCleanupDelay = { coordinator.cancel() }

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.postedPasteCount == 1)
    #expect(environment.restored != nil)
}

@Test @MainActor
func taskCancellationAfterKeyStillUsesNonCancellableCleanupDelay() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    var pasteTask: Task<PasteOutcome, Never>!
    environment.onCleanupDelay = { pasteTask.cancel() }
    pasteTask = Task { await coordinator.paste(text: "new", to: target, sessionID: UUID()) }

    let outcome = await pasteTask.value
    await coordinator.finishPendingCleanup()
    #expect(outcome == .sent)
    #expect(environment.cleanupDelays == [.milliseconds(1_200)])
    #expect(environment.restored != nil)
}

@Test @MainActor
func repeatedSessionIsNeverPastedTwice() async {
    let environment = FakePasteEnvironment()
    let coordinator = PasteCoordinator(environment: environment)
    let sessionID = UUID()

    #expect(await coordinator.paste(text: "one", to: target, sessionID: sessionID) == .sent)
    #expect(await coordinator.paste(text: "two", to: target, sessionID: sessionID) == .failed("该会话已尝试粘贴"))
    #expect(environment.postedPasteCount == 1)
}

@Test @MainActor
func focusFailureDoesNotMutateClipboard() async {
    let environment = FakePasteEnvironment()
    environment.focused = false
    let coordinator = PasteCoordinator(environment: environment)

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .failed("无法确认粘贴目标"))
    #expect(environment.restored == nil)
    #expect(environment.postedPasteCount == 0)
}

@Test @MainActor
func invalidSnapshotAndWriteFailureFailClosed() async {
    let snapshotEnvironment = FakePasteEnvironment()
    snapshotEnvironment.snapshotResult = .failure(FakeError())
    let snapshotCoordinator = PasteCoordinator(environment: snapshotEnvironment)
    #expect(await snapshotCoordinator.paste(text: "new", to: target, sessionID: UUID()) == .failed("无法完整读取剪贴板"))

    let writeEnvironment = FakePasteEnvironment()
    writeEnvironment.writeResult = .failure(FakeError())
    let writeCoordinator = PasteCoordinator(environment: writeEnvironment)
    #expect(await writeCoordinator.paste(text: "new", to: target, sessionID: UUID()) == .failed("无法写入剪贴板"))
    #expect(writeEnvironment.postedPasteCount == 0)
    #expect(writeEnvironment.restored == nil)
}

@Test @MainActor
func writeFailureDoesNotOverwriteConcurrentUserCopy() async {
    let environment = FakePasteEnvironment()
    environment.writeResult = .failure(PasteboardMutationError(ownedChangeCount: 3))
    environment.afterWriteFailureChangeCount = 4
    let coordinator = PasteCoordinator(environment: environment)

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .failed("无法写入剪贴板"))
    #expect(environment.restored == nil)
}

@Test @MainActor
func userCopyDuringRestorePrebuildIsNeverCleared() async {
    let environment = FakePasteEnvironment()
    environment.beforeRestore = { environment.changeCount += 1 }
    let coordinator = PasteCoordinator(environment: environment)

    #expect(await coordinator.paste(text: "new", to: target, sessionID: UUID()) == .sent)
    await coordinator.finishPendingCleanup()
    #expect(environment.restored == nil)
}

@Test @MainActor
func nativeAdapterDoesNotClaimCopyBetweenClearAndSet() {
    let pasteboard = RacingPasteboard()
    pasteboard.copyBetweenClearAndSet = true
    let environment = AppKitPasteEnvironment(pasteboard: pasteboard)

    do {
        _ = try environment.writePlainText("new", transient: true)
        Issue.record("Expected ownership race to fail")
    } catch let error as PasteboardMutationError {
        #expect(error.ownedChangeCount == 11)
        #expect(pasteboard.changeCount == 12)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test @MainActor
func revokedAccessibilityBeforeKeyFailsUnsentAndRestoresClipboard() async {
    let environment = FakePasteEnvironment()
    environment.onDelay = { index in if index == 1 { environment.accessibility = false } }
    let coordinator = PasteCoordinator(environment: environment)

    let outcome = await coordinator.paste(text: "new", to: target, sessionID: UUID())
    #expect(outcome == .failed("辅助功能权限已失效"))
    #expect(!outcome.wasIssued)
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored != nil)
}

@Test @MainActor
func emptyTextFailsBeforeEnvironmentMutation() async {
    let environment = FakePasteEnvironment()
    environment.focused = false
    let coordinator = PasteCoordinator(environment: environment)

    #expect(await coordinator.paste(text: " \n", to: target, sessionID: UUID()) == .failed("没有可粘贴的文字"))
    #expect(environment.postedPasteCount == 0)
    #expect(environment.restored == nil)
}

@Test @MainActor
func cleanupFailureAfterKeyPreservesIssuedTruth() async {
    let environment = FakePasteEnvironment()
    environment.restoreSucceeds = false
    let coordinator = PasteCoordinator(environment: environment)

    let sessionID = UUID()
    var failureID: UUID?
    coordinator.setCleanupFailureHandler { failureID = $0 }
    let outcome = await coordinator.paste(text: "new", to: target, sessionID: sessionID)
    await coordinator.finishPendingCleanup()
    #expect(outcome == .sent)
    #expect(failureID == sessionID)
    #expect(outcome.wasIssued)
}

@Test @MainActor
func secureFieldAndHeldModifiersPreventKeyEvent() async {
    let secureEnvironment = FakePasteEnvironment()
    secureEnvironment.secure = true
    let secureCoordinator = PasteCoordinator(environment: secureEnvironment)
    #expect(await secureCoordinator.paste(text: "new", to: target, sessionID: UUID()) == .failed("安全输入框不允许自动粘贴"))

    let modifierEnvironment = FakePasteEnvironment()
    modifierEnvironment.modifiersReleased = false
    let modifierCoordinator = PasteCoordinator(environment: modifierEnvironment)
    #expect(await modifierCoordinator.paste(text: "new", to: target, sessionID: UUID()) == .failed("修饰键未释放"))
    #expect(modifierEnvironment.postedPasteCount == 0)
    #expect(modifierEnvironment.restored != nil)
}

@Test @MainActor func configuredRemoteApplicationsUseIndependentPasteKeysAndCleanup() async throws {
    for usesControl in [false, true] {
        let env = FakePasteEnvironment()
        env.capturedTarget = .init(pid: 45, bundleID: "test.remote", name: "Remote")
        let coordinator = PasteCoordinator(environment: env)
        coordinator.setRemoteApplications([.init(bundleID: "test.remote", name: "Remote", usesControl: usesControl)])
        let captured = try #require(coordinator.captureTarget())
        coordinator.setRemoteApplications([])
        #expect(await coordinator.paste(text: "text", to: captured, sessionID: UUID()) == .sent)
        await coordinator.finishPendingCleanup()
        #expect(env.postedUsingControl == usesControl)
        #expect(env.delays.first == .seconds(2))
        #expect(env.cleanupDelays == [.seconds(3)])
        #expect(env.restored != nil)
    }
}

@Test @MainActor func remoteApplicationConfigurationNeverLeaksToLocalApps() async throws {
    let env = FakePasteEnvironment()
    env.capturedTarget = .init(pid: 45, bundleID: "test.local", name: "Local")
    env.onDeviceQuery = { Issue.record("Local paste must not query remote devices") }
    let coordinator = PasteCoordinator(environment: env)
    coordinator.setRemoteDevices(["PC": true])
    coordinator.setRemoteApplications([.init(bundleID: "test.remote", name: "Remote", usesControl: true)])
    let captured = try #require(coordinator.captureTarget())
    #expect(captured.remoteUsesControl == nil)
    #expect(await coordinator.paste(text: "text", to: captured, sessionID: UUID()) == .sent)
    #expect(!env.postedUsingControl)
    #expect(env.delays.first == .zero)
}

@Test @MainActor func genericRemoteCancellationAndClipboardChangeNeverSendPaste() async throws {
    for cancel in [false, true] {
        let env = FakePasteEnvironment()
        env.capturedTarget = .init(pid: 45, bundleID: "test.remote", name: "Remote")
        let coordinator = PasteCoordinator(environment: env)
        coordinator.setRemoteApplications([.init(bundleID: "test.remote", name: "Remote", usesControl: true)])
        let captured = try #require(coordinator.captureTarget())
        env.onDelay = { _ in if cancel { coordinator.cancel() } else { env.changeCount = 99 } }
        let outcome = await coordinator.paste(text: "text", to: captured, sessionID: UUID())
        #expect(!outcome.wasIssued && env.postedPasteCount == 0)
        if !cancel { #expect(env.restored == nil) }
    }
}

@Test @MainActor func localPasteReportsSentBeforeClipboardCleanupFinishes() async {
    let environment = FakePasteEnvironment()
    environment.pauseCleanup = true
    let coordinator = PasteCoordinator(environment: environment)
    let outcome = await coordinator.paste(text: "new", to: target, sessionID: UUID())
    #expect(outcome == .sent)
    #expect(environment.postedPasteCount == 1)
    #expect(environment.restored == nil)
    while environment.cleanupContinuation == nil { await Task.yield() }
    #expect(environment.cleanupDelays == [.milliseconds(1_200)])
    environment.cleanupContinuation?.resume()
    await coordinator.finishPendingCleanup()
    #expect(environment.restored != nil)
}
