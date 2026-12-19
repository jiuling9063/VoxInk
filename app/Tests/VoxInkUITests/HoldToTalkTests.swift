import Foundation
import Synchronization
import Testing
import VoxInkCore
@testable import VoxInkUI

@MainActor private final class HoldRecorder: AudioRecording {
    var isRecording = false
    var duration = 1.0
    var lastRecordingReachedLimit = false
    var starts = 0
    var stops = 0
    var waitForPermission = false
    var permissionAllowed = true
    var permission: CheckedContinuation<Bool, Never>?
    func requestPermission() async -> Bool {
        if waitForPermission { return await withCheckedContinuation { permission = $0 } }
        return permissionAllowed
    }
    var delayStart = false
    var pendingStart: CheckedContinuation<Void, Never>?
    func start() async throws {
        starts += 1
        if delayStart { await withCheckedContinuation { pendingStart = $0 } }
        try Task.checkCancellation()
        isRecording = true
    }
    var delayStop = false
    var pendingStop: CheckedContinuation<Void, Never>?
    func stop() async throws -> URL {
        stops += 1
        isRecording = false
        if delayStop { await withCheckedContinuation { pendingStop = $0 } }
        return URL(fileURLWithPath: "/hold-fixture.wav")
    }
    func sample() -> AudioCaptureSample { .init(elapsed: duration, level: 0.5) }
    func cancel() { isRecording = false }
}

private actor HoldTranscriber: TranscriptionService {
    func prepare() async throws {}
    func transcribe(url: URL) async throws -> String { "軟體平台，English 123。" }
    func cancel() async {}
}

@MainActor private final class HoldPaste: PasteService {
    var accessibilityGranted = true
    var texts: [String] = []
    var sessions: [UUID] = []
    var outcome: PasteOutcome = .sent
    func requestAccessibility() -> Bool { true }
    func captureTarget() -> PasteTarget? { .init(pid: 123, bundleID: "fixture", name: "Fixture") }
    func paste(text: String, to: PasteTarget, sessionID: UUID) async -> PasteOutcome {
        texts.append(text); sessions.append(sessionID)
        return outcome
    }
    func cancel() {}
}

@MainActor private final class ControlledHoldTranscriber: TranscriptionService {
    enum Failure: Error { case inference }
    var shutdownCount = 0
    var shouldFail = false
    var failure: any Error = Failure.inference
    var blocked = false
    var text = "第一次成功。"
    var pending: CheckedContinuation<String, Never>?
    func prepare() async throws {}
    func transcribe(url: URL) async throws -> String {
        if shouldFail { throw failure }
        if blocked { return await withCheckedContinuation { pending = $0 } }
        return text
    }
    func cancel() async {
        shutdownCount += 1
        // A worker may finish after cancellation; its late result must never be pasted.
        pending?.resume(returning: "取消后迟到的结果。")
        pending = nil
    }
}

@MainActor struct HoldToTalkTests {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(predicate(), "Session did not reach its expected state within 3 seconds")
    }

    private func recordAndRelease(_ store: AppStore) async throws {
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutReleased()
        try await waitUntil { store.canStart }
    }

    @Test func timingSummaryShowsOnlyAttemptedStagesAndHandlesSubmillisecondWrites() {
        var entry = SessionTranscript(text: "测试", original: "测试", date: .now,
                                      recognitionDuration: .milliseconds(1250), polishDuration: nil)
        #expect(entry.timingSummary.contains(L("识别")))
        #expect(!entry.timingSummary.contains(L("润色")))
        #expect(!entry.timingSummary.contains(L("写入")))
        entry.pasteDuration = .microseconds(200)
        #expect(entry.timingSummary.contains(L("写入") + " <1"))
    }

    @Test func fiftyConsecutiveSessionsHaveUniqueSinglePastes() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        for index in 0..<50 {
            store.setShortcutMode(index.isMultiple(of: 2) ? .holdToTalk : .toggle)
            store.handleShortcutPressed()
            try await waitUntil { store.phase == .recording }
            for _ in 0..<5 { store.handleShortcutPressed() }
            store.handleShortcutReleased()
            if store.shortcutMode == .toggle {
                store.handleShortcutPressed(); store.handleShortcutReleased()
            }
            store.handleShortcutReleased()
            try await waitUntil { store.canStart }
            #expect(store.phase == .ready)
            #expect(paste.texts.count == index + 1)
            #expect(!recorder.isRecording)
        }
        #expect(recorder.starts == 50)
        #expect(recorder.stops == 50)
        #expect(Set(paste.sessions).count == 50)
        #expect(paste.texts.allSatisfy { $0 == "软件平台，English 123。" })
        #expect(store.sessionHistory.count == 50)
        #expect(store.sessionHistory.allSatisfy {
            $0.recognitionDuration > .zero && $0.polishDuration == nil && $0.pasteDuration != nil
        })
    }

    @Test func durationLimitFinishesOnceEvenBeforeKeyRelease() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        recorder.duration = 60
        store.handleShortcutPressed()
        try await waitUntil { store.canStart }
        #expect(recorder.stops == 1)
        // Hitting the limit keeps the (possibly cut-off) result in 语落 instead of writing it.
        #expect(paste.texts.isEmpty)
        #expect(store.recordingLimitReached)
        #expect(!store.transcript.isEmpty)
        #expect(store.canPasteAgain)
        store.handleShortcutPressed()
        store.handleShortcutReleased(); store.handleShortcutReleased()
        #expect(recorder.starts == 1)
        #expect(paste.texts.isEmpty)
        recorder.duration = 1
        try await recordAndRelease(store)
        #expect(!store.recordingLimitReached)
        #expect(paste.texts.count == 1)
    }

    @Test(arguments: ShortcutMode.allCases)
    func stoppingAtLimitBetweenMeterTicksNeverPastes(mode: ShortcutMode) async throws {
        let recorder = HoldRecorder(), paste = HoldPaste()
        let store = make(recorder, paste)
        store.setShortcutMode(mode)
        recorder.duration = 59.9
        store.handleShortcutPressed()
        try await waitUntil { store.elapsed == 59.9 }
        if mode == .toggle { store.handleShortcutReleased() }
        recorder.duration = 60
        if mode == .toggle { store.handleShortcutPressed() }
        store.handleShortcutReleased()
        try await waitUntil { store.canStart }
        #expect(recorder.stops == 1 && store.recordingLimitReached)
        #expect(paste.texts.isEmpty)
        #expect(store.canPasteAgain)
    }

    @Test func sleepDuringInferenceKeepsTextButCannotResumeAutomaticPaste() async throws {
        let service = ControlledHoldTranscriber(), paste = HoldPaste()
        let store = AppStore(service: service, pasteService: paste, recorder: HoldRecorder(),
                             preferences: nil, audioCleaner: { _ in })
        service.blocked = true
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutReleased()
        try await waitUntil { service.pending != nil }
        store.handleSystemSleepChange(sleeping: true)
        store.handleSystemSleepChange(sleeping: false)
        service.pending?.resume(returning: "在本机保留。")
        service.pending = nil
        try await waitUntil { store.canStart }
        #expect(store.transcript == "在本机保留。")
        #expect(paste.texts.isEmpty)
        service.blocked = false
        try await recordAndRelease(store)
        #expect(paste.texts == [service.text])
    }

    @Test func finalAudioBufferCanReachTheLimitAfterRelease() async throws {
        let recorder = HoldRecorder(), paste = HoldPaste()
        let store = make(recorder, paste)
        recorder.duration = 59.99
        recorder.delayStop = true
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutReleased()
        try await waitUntil { recorder.pendingStop != nil }
        recorder.lastRecordingReachedLimit = true
        recorder.pendingStop?.resume()
        try await waitUntil { store.canStart }
        #expect(store.recordingLimitReached && paste.texts.isEmpty)
        let held = try #require(store.sessionHistory.first)
        #expect(held.pasteDuration == nil)
        #expect(store.canPasteAgain)
    }

    @Test func cancelledGestureWithoutKeyUpDoesNotSwallowNextPress() async throws {
        let recorder = HoldRecorder(), paste = HoldPaste()
        let store = make(recorder, paste)
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutCancelled()
        try await waitUntil { store.canStart }
        #expect(store.canChangeShortcut)
        store.handleShortcutPressed()
        #expect(!store.canStart)
        await store.cancel()
        #expect(paste.texts.isEmpty)
    }

    @Test func microphonePermissionFailureCanRecoverOnNextHold() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        recorder.permissionAllowed = false
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .failed }
        store.handleShortcutReleased()
        #expect(recorder.starts == 0)
        #expect(paste.texts.isEmpty)
        recorder.permissionAllowed = true
        try await recordAndRelease(store)
        #expect(paste.texts.count == 1)
    }

    @Test func inferenceFailurePreservesPreviousTextAndNextSessionRecovers() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let service = ControlledHoldTranscriber()
        let store = AppStore(service: service, pasteService: paste, recorder: recorder,
                             preferences: nil, audioCleaner: { _ in })
        try await recordAndRelease(store)
        service.shouldFail = true
        try await recordAndRelease(store)
        #expect(store.phase == .failed)
        #expect(store.transcript == "第一次成功。")
        #expect(paste.texts.count == 1)
        service.shouldFail = false; service.text = "恢复成功。"
        try await recordAndRelease(store)
        #expect(store.phase == .ready)
        #expect(paste.texts == ["第一次成功。", "恢复成功。"])
    }

    @Test func silentRecordingNeverPastesAndNextHoldStillWorks() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let service = ControlledHoldTranscriber()
        let store = AppStore(service: service, pasteService: paste, recorder: recorder,
                             preferences: nil, audioCleaner: { _ in })
        service.shouldFail = true; service.failure = QwenTranscriptionService.ServiceError.noSpeech
        try await recordAndRelease(store)
        #expect(store.phase == .ready)
        #expect(store.status.contains("未写入文字"))
        #expect(paste.texts.isEmpty)
        service.shouldFail = false
        try await recordAndRelease(store)
        #expect(paste.texts.count == 1)
    }

    @Test func cancellingRecordingKeepsResidentModelReady() async throws {
        let service = ControlledHoldTranscriber()
        let store = AppStore(service: service, pasteService: HoldPaste(), recorder: HoldRecorder(), preferences: nil)
        store.warmUp()
        try await waitUntil { store.modelState == .ready }
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutCancelled()
        store.handleShortcutReleased()
        try await waitUntil { store.phase == .ready }
        #expect(store.modelState == .ready)
        #expect(service.shutdownCount == 0)
        await store.shutdown()
        #expect(service.shutdownCount == 1)
    }

    @Test func busyKeysAndLateCancelledInferenceCannotLeakIntoNextSession() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let service = ControlledHoldTranscriber()
        let store = AppStore(service: service, pasteService: paste, recorder: recorder,
                             preferences: nil, audioCleaner: { _ in })
        try await recordAndRelease(store)
        service.blocked = true
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutReleased()
        try await waitUntil { service.pending != nil }
        for _ in 0..<10 { store.handleShortcutPressed(); store.handleShortcutReleased() }
        #expect(recorder.starts == 2)
        await store.cancel()
        #expect(store.phase == .ready)
        #expect(store.transcript == "第一次成功。")
        #expect(paste.texts.count == 1)
        service.blocked = false; service.text = "新的会话。"
        try await recordAndRelease(store)
        #expect(paste.texts == ["第一次成功。", "新的会话。"])
    }

    @Test func pasteFailureKeepsResultAndOnlyExplicitRetrySendsAgain() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        paste.outcome = .failed("目标应用不可用")
        try await recordAndRelease(store)
        #expect(store.phase == .failed)
        #expect(store.canPasteAgain)
        #expect(store.transcript == "软件平台，English 123。")
        store.handleShortcutReleased()
        #expect(paste.texts.count == 1)
        paste.outcome = .sent
        store.pasteAgain()
        try await waitUntil { store.canStart }
        #expect(store.phase == .ready)
        #expect(paste.texts.count == 2)
        #expect(Set(paste.sessions).count == 2)
    }

    private func make(_ recorder: HoldRecorder, _ paste: HoldPaste) -> AppStore {
        let store = AppStore(service: HoldTranscriber(), pasteService: paste, recorder: recorder,
                 preferences: nil, audioCleaner: { _ in })
        store.setSpeechLanguage(.mandarin)
        return store
    }

    @Test func releaseStopsOnceAndPastesSimplifiedText() async {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        #expect(store.shortcutMode == .holdToTalk)
        store.handleShortcutPressed()
        while store.phase == .loading { await Task.yield() }
        #expect(store.phase == .recording)
        store.handleShortcutPressed()
        #expect(recorder.starts == 1)
        store.handleShortcutReleased(); store.handleShortcutReleased()
        while !store.canStart { await Task.yield() }
        #expect(recorder.stops == 1)
        #expect(paste.texts == ["软件平台，English 123。"])
        #expect(store.rawTranscript == "軟體平台，English 123。")
        store.pasteAgain(original: true)
        while !store.canStart { await Task.yield() }
        #expect(paste.texts == ["软件平台，English 123。", "軟體平台，English 123。"])
        #expect(store.transcript == "软件平台，English 123。")
    }

    @Test func releaseWhilePermissionPendingNeverStartsLateRecording() async {
        let recorder = HoldRecorder(); recorder.waitForPermission = true
        let paste = HoldPaste(); let store = make(recorder, paste)
        store.handleShortcutPressed()
        while recorder.permission == nil { await Task.yield() }
        store.handleShortcutReleased()
        recorder.permission?.resume(returning: true)
        for _ in 0..<10 { await Task.yield() }
        #expect(store.phase == .ready)
        #expect(recorder.starts == 0)
        #expect(paste.texts.isEmpty)
    }

    @Test(arguments: [false, true])
    func losingSelectedDeviceDuringStartupStopsLateRecording(permission: Bool) async throws {
        let recorder = HoldRecorder(), paste = HoldPaste(), store = make(recorder, paste)
        let mic = InputDevice(id: "mic", name: "USB")
        store.reconcileInputDevices([mic], default: nil)
        store.selectDevice(mic.id)
        recorder.waitForPermission = permission
        recorder.delayStart = !permission
        store.handleShortcutPressed()
        try await waitUntil { recorder.permission != nil || recorder.pendingStart != nil }
        store.reconcileInputDevices([], default: nil)
        recorder.permission?.resume(returning: true)
        recorder.pendingStart?.resume()
        #expect(store.phase == .failed && store.recovery == .deviceDisconnected)
        store.handleShortcutReleased()
        recorder.waitForPermission = false
        recorder.delayStart = false
        try await recordAndRelease(store)
        #expect(paste.texts.count == 1 && recorder.stops == 1)
    }

    @Test func shortPressShowsTransientFeedbackOnlyForThatAttempt() async throws {
        let recorder = HoldRecorder(), paste = HoldPaste(), store = make(recorder, paste)
        recorder.duration = 0.1
        try await recordAndRelease(store)
        #expect(RecordingFeedbackPresentation(store: store).dismissAfter == .seconds(5))
        recorder.duration = 1
        try await recordAndRelease(store)
        #expect(paste.texts.count == 1)
        #expect(RecordingFeedbackPresentation(store: store).dismissAfter == .zero)
    }

    @Test func defaultDeviceChangeKeepsExplicitInputRecording() async throws {
        let recorder = HoldRecorder(), paste = HoldPaste(), store = make(recorder, paste)
        let mic = InputDevice(id: "mic", name: "USB")
        store.reconcileInputDevices([mic], default: nil)
        store.selectDevice(mic.id)
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.reconcileInputDevices([mic], default: mic)
        #expect(store.phase == .recording)
        store.handleShortcutReleased()
        try await waitUntil { store.canStart }
        #expect(paste.texts.count == 1)
    }

    @Test func sleepWhileWaitingForPermissionCannotStartRecordingOnWake() async throws {
        let recorder = HoldRecorder(); recorder.waitForPermission = true
        let paste = HoldPaste(); let store = make(recorder, paste)
        store.handleShortcutPressed()
        try await waitUntil { recorder.permission != nil }
        store.handleSystemSleepChange(sleeping: true)
        store.handleSystemSleepChange(sleeping: false)
        recorder.permission?.resume(returning: true)
        recorder.waitForPermission = false
        try await recordAndRelease(store)
        #expect(recorder.starts == 1 && paste.texts.count == 1)
    }

    @Test(arguments: [false, true])
    func delayedMicStartupCanBeInterruptedAndRetried(sleeping: Bool) async throws {
        let recorder = HoldRecorder(), paste = HoldPaste()
        recorder.delayStart = true
        let store = make(recorder, paste)
        store.handleShortcutPressed()
        try await waitUntil { recorder.pendingStart != nil }
        #expect(store.phase == .loading)
        if sleeping {
            store.handleSystemSleepChange(sleeping: true)
            store.handleSystemSleepChange(sleeping: false)
        } else {
            store.handleShortcutReleased()
        }
        recorder.delayStart = false
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        recorder.pendingStart?.resume()
        recorder.pendingStart = nil
        await Task.yield()
        #expect(store.phase == .recording)
        #expect(paste.texts.isEmpty)
        store.handleShortcutReleased()
        try await waitUntil { store.canStart }
        #expect(paste.texts.count == 1 && recorder.stops == 1)
    }

    @Test func releaseUpdatesFeedbackAndAllowsCancellationWhileInputCloses() async throws {
        let recorder = HoldRecorder(), paste = HoldPaste()
        recorder.delayStop = true
        let cleaned = Mutex<[URL]>([])
        let store = AppStore(service: HoldTranscriber(), pasteService: paste, recorder: recorder,
                             preferences: nil, audioCleaner: { url in cleaned.withLock { $0.append(url) } })
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutReleased()
        #expect(store.phase == .transcribing)
        try await waitUntil { recorder.pendingStop != nil }
        let cancel = Task { await store.cancel() }
        try await waitUntil { store.phase == .cancelling }
        recorder.pendingStop?.resume()
        await cancel.value
        #expect(recorder.stops == 1)
        #expect(cleaned.withLock { $0 } == [URL(fileURLWithPath: "/hold-fixture.wav")])
        #expect(paste.texts.isEmpty)
        #expect(store.canStart)
    }

    @Test func shortTapDoesNotSendEmptyRecording() async {
        let recorder = HoldRecorder(); recorder.duration = 0.05
        let paste = HoldPaste(); let store = make(recorder, paste)
        store.handleShortcutPressed()
        while store.phase == .loading { await Task.yield() }
        store.handleShortcutReleased()
        #expect(store.phase == .ready)
        #expect(!recorder.isRecording)
        #expect(recorder.stops == 0)
        #expect(paste.texts.isEmpty)
    }

    @Test func toggleModeStillRequiresSecondPress() async {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        store.setShortcutMode(.toggle)
        store.handleShortcutPressed()
        while store.phase == .loading { await Task.yield() }
        store.handleShortcutReleased()
        #expect(store.phase == .recording)
        store.setShortcutMode(.holdToTalk)
        #expect(store.shortcutMode == .toggle)
        store.handleShortcutPressed(); store.handleShortcutReleased()
        while !store.canStart { await Task.yield() }
        #expect(paste.texts.count == 1)
    }

    @Test func cancelledHoldDoesNotPasteOnRelease() async {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        store.handleShortcutPressed()
        while store.phase == .loading { await Task.yield() }
        await store.cancel(); store.handleShortcutReleased()
        #expect(paste.texts.isEmpty)
        #expect(!recorder.isRecording)
    }

    @Test func escapeImmediatelyBeforeReleaseCannotSubmitAndNextHoldRecovers() async throws {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        store.handleShortcutPressed()
        try await waitUntil { store.phase == .recording }
        store.handleShortcutCancelled()
        store.handleShortcutReleased()
        #expect(recorder.stops == 0)
        try await waitUntil { store.canStart }
        #expect(paste.texts.isEmpty)
        #expect(!recorder.isRecording)
        try await recordAndRelease(store)
        #expect(recorder.starts == 2)
        #expect(recorder.stops == 1)
        #expect(paste.texts.count == 1)
    }

    @Test func fixedTextModeDoesNotRecordWhenHeldOrReleased() async {
        let recorder = HoldRecorder(); let paste = HoldPaste(); let store = make(recorder, paste)
        store.armFixedTextTest()
        store.handleShortcutPressed(); store.handleShortcutReleased()
        while !store.canStart { await Task.yield() }
        #expect(recorder.starts == 0)
        #expect(paste.texts == ["语落固定文字测试：中文、English、123。"])
        #expect(!store.fixedTextTestArmed)
    }

    @Test func modePreferenceSurvivesNewStore() throws {
        let name = "local.voxink.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = AppStore(service: HoldTranscriber(), preferences: defaults)
        first.setShortcutMode(.toggle)
        let second = AppStore(service: HoldTranscriber(), preferences: defaults)
        #expect(second.shortcutMode == .toggle)
    }
}
