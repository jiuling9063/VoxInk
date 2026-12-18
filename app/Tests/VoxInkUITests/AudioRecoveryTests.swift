import Foundation
import Testing
import VoxInkCore
@testable import VoxInkUI

private actor RecoveryStorageStub: AudioRecoveryStorage {
    var record: RetainedAudio?
    var saveFails = false
    var discardFails = false
    var gateSave = false
    var saveContinuation: CheckedContinuation<Void, Never>?
    private(set) var saves = 0
    init(record: RetainedAudio? = nil) { self.record = record }
    func configure(saveFails: Bool = false, discardFails: Bool = false, gateSave: Bool = false) {
        self.saveFails = saveFails; self.discardFails = discardFails; self.gateSave = gateSave
    }
    func checkReplacement(of id: UUID) async throws {
        if discardFails { throw Failure.disk }
    }
    func save(_ source: URL) async throws -> RetainedAudio {
        if gateSave { await withCheckedContinuation { saveContinuation = $0 } }
        if record != nil { try Task.checkCancellation() }
        if saveFails { throw Failure.disk }
        saves += 1
        let new = RetainedAudio(id: UUID(), createdAt: Date(), url: URL(fileURLWithPath: "/retained-\(saves).wav"))
        record = new
        return new
    }
    func latest() -> RetainedAudio? { record }
    func discard(_ id: UUID) throws {
        if discardFails { throw Failure.disk }
        if record?.id == id { record = nil }
    }
    func purgeExpired() {}
    func releaseSave() { saveContinuation?.resume(); saveContinuation = nil }
    enum Failure: Error { case disk }
}

@MainActor private final class RecoveryTranscriber: TranscriptionService {
    var failure: (any Error)?
    var text = "軟體恢復成功。"
    var urls: [URL] = []
    var blocked = false
    var continuation: CheckedContinuation<String, Never>?
    var blockPreparation = false
    var preparation: CheckedContinuation<Void, Never>?
    func prepare() async throws {
        if blockPreparation { await withCheckedContinuation { preparation = $0 } }
    }
    func transcribe(url: URL) async throws -> String {
        urls.append(url)
        if let failure { throw failure }
        if blocked { return await withCheckedContinuation { continuation = $0 } }
        return text
    }
    func cancel() async {
        continuation?.resume(returning: "迟到文字"); continuation = nil
        preparation?.resume(); preparation = nil
    }
}

@MainActor private final class RecoveryPaste: PasteService {
    var accessibilityGranted = true
    var calls = 0
    var outcome: PasteOutcome = .sent
    func requestAccessibility() -> Bool { true }
    func captureTarget() -> PasteTarget? { .init(pid: 123, bundleID: "fixture", name: "Fixture") }
    func paste(text: String, to: PasteTarget, sessionID: UUID) async -> PasteOutcome { calls += 1; return outcome }
    func cancel() {}
}

@MainActor private final class RecoveryRecorder: AudioRecording {
    var isRecording = false
    var lastRecordingReachedLimit = false
    func requestPermission() async -> Bool { true }
    func start() throws { isRecording = true }
    func stop() throws -> URL { isRecording = false; return URL(fileURLWithPath: "/prepared.wav") }
    func sample() -> AudioCaptureSample { .init(elapsed: 1, level: 0.5) }
    func cancel() { isRecording = false }
}

@MainActor private final class CopyResultProbe { var succeeds = false }

@MainActor private final class UnavailableCredentials: ModelCredentialStorage {
    func read(_ id: UUID) throws -> String? { throw CloudServiceError.keychain }
    func write(_ value: String?, for id: UUID) throws { throw CloudServiceError.keychain }
}

@MainActor struct AudioRecoveryTests {
    private let source = URL(fileURLWithPath: "/prepared.wav")
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(condition())
    }
    private func make(_ service: RecoveryTranscriber, _ storage: RecoveryStorageStub,
                      paste: RecoveryPaste = RecoveryPaste(), copy: @escaping @MainActor (String) -> Bool = { _ in true }) -> AppStore {
        AppStore(service: service, pasteService: paste, recorder: RecoveryRecorder(), preferences: nil,
                 audioPreparer: { $0 }, audioCleaner: { _ in }, audioRecovery: storage, clipboardWriter: copy)
    }

    @Test func removingSelectedInputRestoresDefaultAndInterruptsRecording() async throws {
        let storage = RecoveryStorageStub(), paste = RecoveryPaste()
        let store = make(RecoveryTranscriber(), storage, paste: paste)
        let builtin = InputDevice(id: "builtin", name: "Built-in")
        let headset = InputDevice(id: "headset", name: "Headset")
        store.reconcileInputDevices([builtin, headset], default: builtin)
        store.selectDevice(headset.id)
        #expect(store.inputDeviceName == headset.name)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        store.reconcileInputDevices([builtin], default: builtin)
        try await wait { store.phase == .failed }
        #expect(store.recovery == .deviceDisconnected && store.retainedAudio != nil)
        #expect(store.selectedDeviceUID == nil && store.inputDeviceName == builtin.name)
        #expect(paste.calls == 0 && store.deviceNotice != nil)
        store.deviceNotice = nil
        store.reconcileInputDevices([builtin], default: builtin)
        #expect(store.deviceNotice == nil)
    }

    @Test func cancellingNewRecordingPreservesPreviouslyRecoverableAudio() async throws {
        let storage = RecoveryStorageStub()
        let store = make(RecoveryTranscriber(), storage)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        await store.cancel()
        #expect(store.retainedAudio == previous)
        #expect(await storage.record == previous)
    }

    @Test func interruptedRecorderRetainsAudioWithoutTranscribingOrPasting() async throws {
        let recorder = RecoveryRecorder(), paste = RecoveryPaste(), service = RecoveryTranscriber()
        let store = AppStore(service: service, pasteService: paste, recorder: recorder, preferences: nil,
                             audioCleaner: { _ in }, audioRecovery: RecoveryStorageStub())
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        recorder.isRecording = false
        try await wait { store.phase == .failed }
        #expect(store.retainedAudio != nil)
        #expect(store.recovery == .deviceDisconnected)
        #expect(service.urls.isEmpty && paste.calls == 0)
    }

    @Test(arguments: [false, true])
    func wakeRecoversSuspendedRecordingOnceEvenIfSleepNotificationWasMissed(missedSleep: Bool) async throws {
        let recorder = RecoveryRecorder(), paste = RecoveryPaste(), service = RecoveryTranscriber()
        let storage = RecoveryStorageStub()
        let store = AppStore(service: service, pasteService: paste, recorder: recorder, preferences: nil,
                             audioCleaner: { _ in }, audioRecovery: storage)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording && store.level > 0 }
        if !missedSleep {
            recorder.isRecording = false
            store.handleSystemSleepChange(sleeping: true)
        }
        store.handleSystemSleepChange(sleeping: false)
        store.handleShortcutReleased()
        try await wait { store.phase == .failed }
        #expect(store.level == 0 && !recorder.isRecording)
        #expect(store.recovery == .deviceDisconnected && store.retainedAudio != nil)
        #expect(await storage.saves == 1)
        #expect(service.urls.isEmpty && paste.calls == 0)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        await store.cancel()
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedRecordingKeepsLocalRetryOnlyForOriginalAudio(sleep: Bool, saveFails: Bool) async throws {
        let service = RecoveryTranscriber(), storage = RecoveryStorageStub()
        let store = AppStore(service: service, pasteService: RecoveryPaste(), recorder: RecoveryRecorder(),
                             preferences: nil, modelCredentials: UnavailableCredentials(),
                             audioCleaner: { _ in }, audioRecovery: storage)
        store.warmUp()
        try await wait { store.modelState == .ready }
        var connection = ModelConnection()
        connection.purpose = .transcription
        connection.name = "fixture"; connection.model = "fixture"; connection.baseURL = "https://fixture.invalid"
        try store.saveAndSelectModelConnection(connection, apiKey: nil)
        await store.transcribePrepared(source)
        let first = try #require(store.retainedAudio)
        try #require(store.localRetryAvailable)

        await storage.configure(saveFails: saveFails)
        let device = InputDevice(id: "headset", name: "Headset")
        store.reconcileInputDevices([device], default: device)
        store.beginRecording()
        try await wait { store.phase == .recording }
        if sleep { store.handleSystemSleepChange(sleeping: true) }
        else { store.reconcileInputDevices([], default: nil) }
        try await wait { store.phase == .failed }
        if sleep { store.handleSystemSleepChange(sleeping: false) }
        #expect(store.canRetryAudio)
        #expect((store.retainedAudio == first) == saveFails)
        #expect(store.localRetryAvailable == saveFails)
        store.retryRetainedAudio(useLocal: true)
        try await wait { store.canStart }
        #expect(service.urls == (saveFails ? [first.url] : []))
    }

    @Test func failureRetryKeepsDeadlineAndNeverAutomaticallyPastes() async throws {
        let service = RecoveryTranscriber(); service.failure = RecoveryStorageStub.Failure.disk
        let storage = RecoveryStorageStub(); let paste = RecoveryPaste(); let store = make(service, storage, paste: paste)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        store.handleShortcutReleased()
        try await wait { store.canStart }
        let record = try #require(store.retainedAudio)
        #expect(store.phase == .failed)
        #expect(store.status.contains("可重试识别"))
        service.failure = nil
        store.retryRetainedAudio()
        try await wait { store.canStart }
        #expect(store.transcript == "软件恢复成功。")
        #expect(store.retainedAudio == record)
        #expect(service.urls.last == record.url)
        #expect(await storage.saves == 1)
        #expect(paste.calls == 0)
        #expect(store.canPasteAgain)
        store.pasteAgain()
        try await wait { store.canStart }
        #expect(paste.calls == 1)
        #expect(store.retainedAudio == nil)
        #expect(await storage.record == nil)
    }

    @Test func successfulAutomaticPasteNeedsNoRetainedAudio() async throws {
        let service = RecoveryTranscriber(); let storage = RecoveryStorageStub(); let paste = RecoveryPaste()
        let store = make(service, storage, paste: paste)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        store.handleShortcutReleased()
        try await wait { store.canStart }
        #expect(paste.calls == 1)
        #expect(await storage.saves == 0)
        #expect(store.retainedAudio == nil)
    }

    @Test func pasteFailureRetainsUntilExplicitSuccessfulPaste() async throws {
        let service = RecoveryTranscriber(); let storage = RecoveryStorageStub(); let paste = RecoveryPaste()
        paste.outcome = .failed("目标不可用")
        let store = make(service, storage, paste: paste)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        store.handleShortcutReleased()
        try await wait { store.canStart }
        #expect(store.retainedAudio != nil)
        paste.outcome = .sent
        store.pasteAgain()
        try await wait { store.canStart }
        #expect(store.retainedAudio == nil)
    }

    @Test func previewSurvivesQuitAndRestoresWithoutTranscriptionOrTarget() async throws {
        let storage = RecoveryStorageStub(); let service = RecoveryTranscriber(); let first = make(service, storage)
        await first.transcribePrepared(source)
        let record = try #require(first.retainedAudio)
        await first.shutdown()
        #expect(await storage.record == record)
        let nextService = RecoveryTranscriber(); let next = make(nextService, storage)
        next.prepareForUse()
        try await wait { next.canStart }
        #expect(next.retainedAudio == record)
        #expect(nextService.urls.isEmpty)
        #expect(next.transcript.isEmpty)
        #expect(!next.canPasteAgain)
        await next.shutdown()
    }

    @Test func successfulCopyDeletesButFailedCopyKeepsAudio() async throws {
        let storage = RecoveryStorageStub(); let copy = CopyResultProbe()
        let store = make(RecoveryTranscriber(), storage, copy: { _ in copy.succeeds })
        await store.transcribePrepared(source)
        store.copyResult()
        #expect(store.retainedAudio != nil)
        copy.succeeds = true; store.copyResult()
        try await wait { store.canStart }
        #expect(store.retainedAudio == nil)
        #expect(await storage.record == nil)
    }

    @Test func quittingDuringModelReloadPreservesPreviousRecoverableAudio() async throws {
        let storage = RecoveryStorageStub(); let service = RecoveryTranscriber(); let store = make(service, storage)
        await store.transcribePrepared(source)
        let record = try #require(store.retainedAudio)
        service.blockPreparation = true
        store.warmUp()
        try await wait { service.preparation != nil }
        await store.shutdown()
        #expect(await storage.record == record)
        #expect(store.retainedAudio == record)
    }

    @Test func cancellingUnrelatedWorkNeverDeletesThePreviousRecording() async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber()
        let store = make(service, storage)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        service.blockPreparation = true
        store.warmUp()
        try await wait { service.preparation != nil }
        await store.cancel()
        #expect(store.retainedAudio == previous)
        #expect(await storage.record == previous)
        store.scheduleFixedTextTest()
        await store.cancel()
        #expect(await storage.record == previous)
    }

    @Test func quittingDuringRetryLeavesTheOriginalRecordingRecoverable() async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber()
        let store = make(service, storage)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        service.blocked = true
        store.retryRetainedAudio()
        try await wait { service.continuation != nil }
        await store.shutdown()
        #expect(await storage.record == previous)
    }

    @Test func historyCopyCleansOnlyTheMatchingAudioEvenWithIdenticalText() async throws {
        let storage = RecoveryStorageStub(), copy = CopyResultProbe()
        let store = make(RecoveryTranscriber(), storage, copy: { _ in copy.succeeds })
        await store.transcribePrepared(source)
        let first = try #require(store.sessionHistory.first)
        await store.transcribePrepared(source)
        let second = try #require(store.sessionHistory.first)
        let record = try #require(store.retainedAudio)
        #expect(first.text == second.text)
        #expect(!store.copyHistory(second))
        copy.succeeds = true
        #expect(store.copyHistory(first))
        try await wait { store.canStart }
        #expect(await storage.record == record)
        store.retryRetainedAudio()
        try await wait { store.canStart }
        store.armFixedTextTest()
        store.handleGlobalShortcut()
        try await wait { store.canStart }
        #expect(await storage.record == record)
        #expect(store.copyHistory(second))
        try await wait { store.canStart }
        #expect(store.retainedAudio == nil)
        #expect(await storage.record == nil)
    }

    @Test func copyingHistoryAfterNewFailurePreservesItsRecovery() async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber()
        let store = make(service, storage)
        await store.transcribePrepared(source)
        let entry = try #require(store.sessionHistory.first)
        service.failure = RecoveryStorageStub.Failure.disk
        await store.transcribePrepared(source)
        let record = try #require(store.retainedAudio)
        #expect(store.copyHistory(entry))
        try await wait { store.canStart }
        #expect(await storage.record == record)
        #expect(store.phase == .failed && store.recovery == .reloadModel)
    }

    @Test func historyKeepsEachOriginalAndClearingDoesNotRemoveWorkbenchOrAudio() async throws {
        let service = RecoveryTranscriber(), storage = RecoveryStorageStub()
        var copied: [String] = []
        let store = make(service, storage, copy: { copied.append($0); return true })
        store.setSpeechLanguage(.mandarin)
        await store.transcribePrepared(source)
        let previous = try #require(store.sessionHistory.first)
        service.text = "今天开会。"
        await store.transcribePrepared(source)
        let current = try #require(store.sessionHistory.first)
        let audio = try #require(store.retainedAudio)
        #expect(store.sessionCharacterCount == "软件恢复成功。今天开会。".count)
        #expect(current.original == nil)
        #expect(store.copyHistory(previous, original: true))
        #expect(store.copyHistory(previous))
        #expect(copied == ["軟體恢復成功。", "软件恢复成功。"])
        store.clearSessionHistory()
        #expect(store.sessionHistory.isEmpty && store.sessionCharacterCount == 0)
        #expect(!store.copyHistory(previous) && !store.copyHistory(current))
        #expect(store.transcript == "今天开会。" && store.retainedAudio == audio)
        store.copyResult()
        try await wait { store.canStart }
        #expect(copied == ["軟體恢復成功。", "软件恢复成功。", "今天开会。"])
        #expect(await storage.record == nil)
    }

    @Test func startupChecksCannotBeSkippedByCancellingModelPreparation() async throws {
        let audio = RetainedAudio(id: UUID(), createdAt: Date(), url: source)
        let storage = RecoveryStorageStub(record: audio), service = RecoveryTranscriber()
        service.blockPreparation = true
        let store = make(service, storage)
        store.prepareForUse()
        #expect(!store.canCancel)
        await store.cancel()
        try await wait { service.preparation != nil }
        #expect(store.canCancel && store.retainedAudio == audio)
        await store.cancel()
        #expect(await storage.record == audio)
        await store.shutdown()
    }

    @Test func copyingPreviousTextDoesNotDeleteNewFailedAudio() async throws {
        let service = RecoveryTranscriber(); let storage = RecoveryStorageStub(); let store = make(service, storage)
        await store.transcribePrepared(source)
        service.failure = RecoveryStorageStub.Failure.disk
        await store.transcribePrepared(source)
        let failedRecord = try #require(store.retainedAudio)
        store.copyResult()
        try await wait { store.canStart }
        #expect(store.retainedAudio == failedRecord)
        #expect(await storage.record == failedRecord)
    }

    @Test func rejectedSpeechKeepsAudioWithoutPastingOrAssociatingPreviousText() async throws {
        let service = RecoveryTranscriber(); let storage = RecoveryStorageStub(); let paste = RecoveryPaste()
        let store = make(service, storage, paste: paste)
        await store.transcribePrepared(source)
        let previous = store.transcript
        service.failure = QwenTranscriptionService.ServiceError.noSpeechDetected
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        store.handleShortcutReleased()
        try await wait { store.canStart }
        let record = try #require(store.retainedAudio)
        #expect(paste.calls == 0)
        #expect(store.transcript == previous)
        #expect(store.status.contains("没有检测到清晰语音"))
        store.copyResult()
        try await wait { store.canStart }
        #expect(store.retainedAudio == record)
        store.retryRetainedAudio()
        try await wait { store.canStart }
        #expect(!store.status.contains("重试识别完成"))
        #expect(store.modelState == .ready)
        #expect(store.retainedAudio == record)
        #expect(paste.calls == 0)
        service.failure = nil
        store.retryRetainedAudio()
        try await wait { store.canStart }
        #expect(store.status.contains("重试识别完成"))
        #expect(paste.calls == 0)
        store.copyResult()
        try await wait { store.canStart }
        #expect(store.retainedAudio == nil)
    }

    @Test func cancellingRetryDeletesAudioAndRejectsLateText() async throws {
        let service = RecoveryTranscriber(); let storage = RecoveryStorageStub(); let store = make(service, storage)
        await store.transcribePrepared(source)
        let previous = store.transcript
        service.blocked = true; store.retryRetainedAudio()
        try await wait { service.continuation != nil }
        await store.cancel()
        #expect(store.retainedAudio == nil)
        #expect(await storage.record == nil)
        #expect(store.transcript == previous)
    }

    private func waitForSave(_ storage: RecoveryStorageStub) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await storage.saveContinuation == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await storage.saveContinuation != nil)
    }

    @Test(arguments: [true, false])
    func shutdownFinishesPendingRecoverySave(interrupted: Bool) async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber()
        await storage.configure(gateSave: true)
        service.failure = RecoveryStorageStub.Failure.disk
        let store = make(service, storage)
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        if interrupted { store.handleSystemSleepChange(sleeping: true) }
        else { store.handleShortcutReleased() }
        try await waitForSave(storage)
        let shutdown = Task { await store.shutdown() }
        try await wait { store.phase == .cancelling }
        await storage.releaseSave()
        await shutdown.value
        #expect(await storage.record != nil)
    }

    @Test func shutdownInvalidatesScheduledPasteBeforeWaitingForDownload() async throws {
        let service = RecoveryTranscriber(), paste = RecoveryPaste()
        service.blockPreparation = true
        let store = AppStore(service: service, pasteService: paste, preferences: nil, microphoneStatus: { .authorized })
        store.refreshPermissions()
        store.configureShortcutRegistration { _ in true }
        store.chooseSetupUsage(.local)
        store.prepareAndAdvanceSetup()
        try await wait { service.preparation != nil }
        store.startSetupTextTest()
        store.handleGlobalShortcut()
        try #require(store.phase == .pasting && paste.calls == 0)
        await store.shutdown()
        #expect(paste.calls == 0)
    }

    @Test(arguments: [true, false])
    func copyingCurrentHistoryResolvesPasteAndLimitNotices(atLimit: Bool) async throws {
        let recorder = RecoveryRecorder(), paste = RecoveryPaste()
        paste.outcome = .fieldUnavailable
        let store = AppStore(service: RecoveryTranscriber(), pasteService: paste, recorder: recorder,
                             preferences: nil, audioCleaner: { _ in }, audioRecovery: RecoveryStorageStub(),
                             clipboardWriter: { _ in true })
        store.deferSetup()
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        recorder.lastRecordingReachedLimit = atLimit
        store.handleShortcutReleased()
        try await wait { store.canStart }
        try #require(atLimit ? store.recordingLimitReached : store.recovery == .fieldUnavailable)
        let entry = try #require(store.sessionHistory.first)
        try #require(store.copyHistory(entry))
        try await wait { store.canStart }
        #expect(store.retainedAudio == nil && store.phase == .ready)
        #expect(store.recovery == nil && !store.recordingLimitReached)
    }

    @Test func cancellationWaitsForLateSaveAndRemovesIt() async throws {
        let storage = RecoveryStorageStub(); await storage.configure(gateSave: true)
        let store = make(RecoveryTranscriber(), storage)
        store.importAudio(source)
        try await waitForSave(storage)
        let cancel = Task { await store.cancel() }
        try await wait { store.phase == .cancelling }
        await storage.releaseSave()
        await cancel.value
        #expect(await storage.record == nil)
        #expect(store.retainedAudio == nil)
        #expect(store.phase == .ready)
    }

    @Test(arguments: [false, true], [false, true])
    func failedSaveNeverOffersRetryOfUnsavedSpeech(hasPrevious: Bool, unclear: Bool) async throws {
        let service = RecoveryTranscriber(), storage = RecoveryStorageStub()
        let store = make(service, storage)
        if hasPrevious { await store.transcribePrepared(source) }
        let previous = store.retainedAudio
        await storage.configure(saveFails: true)
        if unclear { service.failure = QwenTranscriptionService.ServiceError.noSpeechDetected }
        else { service.failure = RecoveryStorageStub.Failure.disk }
        await store.transcribePrepared(URL(fileURLWithPath: "/second.wav"))
        #expect(!store.status.contains("重试"))
        #expect(store.status.contains(unclear ? "没有检测到清晰语音" : "识别失败"))
        if !unclear { #expect(store.recovery == .reloadModel) }
        #expect(store.recoveryStorageWarning?.contains("上一条") == hasPrevious)
        #expect(store.canRetryAudio == hasPrevious)
        if let previous {
            service.failure = nil
            store.retryRetainedAudio()
            try await wait { store.canStart }
            #expect(service.urls.last == previous.url)
            #expect(store.retainedAudio == previous)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func retryAdviceRequiresSavedAudio(detectorFailed: Bool, saveFails: Bool) async {
        let service = RecoveryTranscriber(), storage = RecoveryStorageStub()
        let store = make(service, storage)
        await storage.configure(saveFails: saveFails)
        if detectorFailed { service.failure = SpeechActivityError.unavailable }
        else { service.text = " " }
        await store.transcribePrepared(source)
        #expect(store.status.contains(detectorFailed ? "语音检测" : "没有识别到文字"))
        #expect(store.status.contains("重试") == !saveFails)
        #expect(store.canRetryAudio == !saveFails)
        #expect(store.recovery == .recordAgain)
    }

    @Test func storageFailureStillShowsRecognizedText() async {
        let storage = RecoveryStorageStub(); await storage.configure(saveFails: true)
        let store = make(RecoveryTranscriber(), storage)
        await store.transcribePrepared(source)
        #expect(store.transcript == "软件恢复成功。")
        #expect(store.phase == .ready)
        #expect(store.recoveryStorageWarning != nil)
        #expect(store.retainedAudio == nil)
    }

    @Test func expiredAudioCannotRetryAndMaintenanceDeletesIt() async throws {
        let record = RetainedAudio(id: UUID(), createdAt: Date().addingTimeInterval(-86_401), url: source)
        let storage = RecoveryStorageStub(record: record); let store = make(RecoveryTranscriber(), storage)
        store.prepareForUse()
        try await wait { store.canStart }
        #expect(!store.canRetryAudio)
        await store.removeExpiredAudio()
        #expect(store.retainedAudio == nil)
        #expect(await storage.record == nil)
        await store.shutdown()
    }

    @Test func staleDeleteConfirmationCannotRemoveNewAudio() async throws {
        let storage = RecoveryStorageStub(), store = make(RecoveryTranscriber(), storage)
        await store.transcribePrepared(source)
        let old = try #require(store.retainedAudio)
        await store.transcribePrepared(source)
        let current = try #require(store.retainedAudio)
        try #require(current.id != old.id)
        store.deleteRetainedAudio(ifMatching: old.id)
        try await wait { store.canStart }
        #expect(await storage.record == current)
        #expect(store.retainedAudio == current)
        store.deleteRetainedAudio(ifMatching: current.id)
        try await wait { store.canStart }
        #expect(await storage.record == nil)
        #expect(store.retainedAudio == nil && !store.transcript.isEmpty)
    }

    @Test(arguments: [false, true])
    func newRecognitionCannotLosePreviousAudioOnCancelOrQuit(quit: Bool) async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber()
        let store = make(service, storage)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        service.blocked = true
        store.importAudio(source)
        try await wait { service.continuation != nil }
        if quit { await store.shutdown() } else { await store.cancel() }
        #expect(await storage.record == previous)
        #expect(store.retainedAudio == previous)
        if !quit {
            store.copyResult()
            try await wait { store.canStart }
            #expect(await storage.record == nil)
        }
    }

    @Test(arguments: [false, true])
    func cancellingPendingReplacementKeepsOriginal(quit: Bool) async throws {
        let storage = RecoveryStorageStub(), store = make(RecoveryTranscriber(), storage)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        await storage.configure(gateSave: true)
        store.importAudio(source)
        try await waitForSave(storage)
        let stop = Task { if quit { await store.shutdown() } else { await store.cancel() } }
        try await wait { store.phase == .cancelling }
        await storage.releaseSave()
        await stop.value
        #expect(await storage.record == previous)
        #expect(store.retainedAudio == previous)
    }

    @Test func silenceDeliveryAndFailedReplacementKeepOriginal() async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber(), paste = RecoveryPaste()
        let store = make(service, storage, paste: paste)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        let entry = try #require(store.sessionHistory.first)
        service.failure = QwenTranscriptionService.ServiceError.noSpeech
        await store.transcribePrepared(source)
        #expect(await storage.record == previous)
        service.failure = nil
        store.handleShortcutPressed()
        try await wait { store.phase == .recording }
        store.handleShortcutReleased()
        try await wait { store.canStart }
        #expect(paste.calls == 1)
        #expect(await storage.record == previous)
        await storage.configure(saveFails: true)
        await store.transcribePrepared(source)
        store.copyResult()
        try await wait { store.canStart }
        #expect(store.recoveryStorageWarning != nil)
        #expect(await storage.record == previous)
        #expect(store.copyHistory(entry))
        try await wait { store.canStart }
        #expect(await storage.record == nil)
    }

    @Test func queuedEscapeCannotDeleteANewerRetryAfterDeviceLoss() async throws {
        let storage = RecoveryStorageStub(), service = RecoveryTranscriber()
        let store = make(service, storage)
        await store.transcribePrepared(source)
        let previous = try #require(store.retainedAudio)
        let mic = InputDevice(id: "usb", name: "USB")
        store.reconcileInputDevices([mic], default: mic)
        store.selectDevice(mic.id)
        store.handleShortcutPressed()
        try #require(store.phase == .loading)
        store.handleShortcutCancelled()
        store.reconcileInputDevices([], default: nil)
        try #require(store.recovery == .deviceDisconnected)
        service.text = "重试成功。"
        store.retryRetainedAudio()
        try await wait { store.canStart }
        #expect(store.transcript == service.text)
        #expect(await storage.record == previous)
    }

    @Test func deletionFailureLeavesActionableState() async throws {
        let storage = RecoveryStorageStub(); let service = RecoveryTranscriber(); let store = make(service, storage)
        await store.transcribePrepared(source)
        await storage.configure(discardFails: true)
        await store.transcribePrepared(source)
        #expect(store.phase == .failed)
        #expect(store.retainedAudio != nil)
        #expect(store.recoveryStorageWarning != nil)
        #expect(service.urls.count == 1)
        store.deleteRetainedAudio()
        try await wait { store.canStart }
        #expect(store.retainedAudio != nil)
    }
}
