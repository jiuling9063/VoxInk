import Darwin
import Foundation
import Testing
@testable import VoxInkCore

private final class RecoveryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_789_000_000)
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

private func recoveryFixture() throws -> (URL, URL) {
    guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    let path = String(cString: resolved); free(resolved)
    let root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("VoxInkRecoveryTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let source = root.appendingPathComponent("source.wav")
    try Data("private audio fixture".utf8).write(to: source)
    return (root, source)
}

struct AudioRecoveryStoreTests {
    @Test(arguments: [
        [-86_500.0, -1, 1], [-86_500.0, 0, 1], [-90_000.0, 1, -301, 2],
        [-86_500.0, -120, -1, 1], [-86_500.0, -101, -1, 1],
        [-86_401.0, -1.5, -1, 1], [-86_500.0, -100.5, -100, -1, 1],
        [-86_400.0, -1, 0, 1], [-86_701.0, -302, -301, 1]
    ])
    func clockCorrectionsKeepFreshRecording(offsets: [TimeInterval]) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        for offset in offsets {
            let instant = first.createdAt.addingTimeInterval(offset)
            let reopened = AudioRecoveryStore(root: directory, now: { instant })
            try await reopened.purgeExpired()
            try #require(try await reopened.latest()?.id == first.id)
        }
        #expect(try Data(contentsOf: first.url) == Data(contentsOf: source))
    }

    @Test func interruptedReplacementRecoversLastSaveDespiteClockRollback() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        let stage = root.appendingPathComponent("stage")
        let bytes = Data("new recording".utf8)
        try bytes.write(to: source)
        let second = try await AudioRecoveryStore(root: stage, now: { first.createdAt.addingTimeInterval(-10) }).save(source)
        // Both metadata files are published but the old recording has not yet been removed.
        try FileManager.default.moveItem(at: second.url.deletingLastPathComponent(),
                                         to: directory.appendingPathComponent(second.id.uuidString))
        let reopened = try #require(try await AudioRecoveryStore(root: directory).latest())
        #expect(reopened.id == second.id)
        #expect(try Data(contentsOf: reopened.url) == bytes)
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
    }

    @Test(arguments: [false, true])
    func correctionRestoresRecordingFromPreviousVersion(hasUptime: Bool) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        let metadata = first.url.deletingLastPathComponent().appendingPathComponent("metadata.json")
        var legacy: [String: Any] = ["id": first.id.uuidString, "createdAt": first.createdAt.timeIntervalSinceReferenceDate]
        if hasUptime {
            legacy["savedUptime"] = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
            legacy["rollbackObservedAt"] = first.createdAt.timeIntervalSinceReferenceDate - 86_500
        }
        try JSONSerialization.data(withJSONObject: legacy).write(to: metadata)
        for offset in [-86_500.0, -1, 1] {
            let instant = first.createdAt.addingTimeInterval(offset)
            let restored = try await AudioRecoveryStore(root: directory, now: { instant }).latest()
            try #require(restored?.id == first.id)
        }
    }

    @Test(arguments: ["complete", "truncated", "unknown"])
    func interruptedReplacementOfLegacyRecording(state: String) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        func makeLegacy(_ record: RetainedAudio) throws {
            let metadata = record.url.deletingLastPathComponent().appendingPathComponent("metadata.json")
            let fields: [String: Any] = ["id": record.id.uuidString, "createdAt": record.createdAt.timeIntervalSinceReferenceDate]
            try JSONSerialization.data(withJSONObject: fields).write(to: metadata)
        }
        try makeLegacy(first)
        let backup = root.appendingPathComponent("backup")
        try FileManager.default.copyItem(at: first.url.deletingLastPathComponent(), to: backup)
        try Data("new recording".utf8).write(to: source)
        let second = try await AudioRecoveryStore(root: directory, now: { first.createdAt.addingTimeInterval(-10) }).save(source)
        try FileManager.default.moveItem(at: backup, to: first.url.deletingLastPathComponent())
        if state == "truncated" { try Data("short".utf8).write(to: second.url) }
        if state == "unknown" { try makeLegacy(second) }
        let reopened = AudioRecoveryStore(root: directory)
        let latest = try #require(try await reopened.latest())
        #expect(latest.id == (state == "complete" ? second.id : first.id))
        if state == "unknown" {
            #expect(try Data(contentsOf: second.url) == Data(contentsOf: source))
            let third = try await reopened.save(source)
            #expect(try await reopened.latest()?.id == third.id)
        }
    }

    @Test(arguments: [nil, Data(), Data("short".utf8)] as [Data?])
    func damagedCopyAtCommitPreservesPreviousRecording(replacement: Data?) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        let original = try Data(contentsOf: first.url)
        try Data("new recording".utf8).write(to: source)
        let saving = AudioRecoveryStore(root: directory, now: {
            let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            if let newer = files?.first(where: { $0.lastPathComponent != first.id.uuidString }) {
                let copy = newer.appendingPathComponent("audio.wav")
                if let replacement { try? replacement.write(to: copy) }
                else { try? FileManager.default.removeItem(at: copy) }
            }
            return Date()
        })
        await #expect(throws: (any Error).self) { try await saving.save(source) }
        #expect(try await AudioRecoveryStore(root: directory).latest() == first)
        #expect(try Data(contentsOf: first.url) == original)
    }

    @Test func vanishedPreviousDirectoryDoesNotUndoNewSave() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        let bytes = Data("new recording".utf8)
        try bytes.write(to: source)
        let saving = AudioRecoveryStore(root: directory, now: {
            try? FileManager.default.removeItem(at: first.url.deletingLastPathComponent())
            return Date()
        })
        let second = try await saving.save(source)
        #expect(try await AudioRecoveryStore(root: directory).latest() == second)
        #expect(try Data(contentsOf: second.url) == bytes)
    }

    @Test(arguments: [false, true])
    func missingPreviousAudioDoesNotBlockNextRecording(lockedMetadata: Bool) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let store = AudioRecoveryStore(root: directory)
        let first = try await store.save(source)
        try await store.checkReplacement(of: first.id)
        let metadata = first.url.deletingLastPathComponent().appendingPathComponent("metadata.json")
        try FileManager.default.removeItem(at: first.url)
        if lockedMetadata { try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: metadata.path) }
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: metadata.path) }
        let bytes = Data("second recording".utf8)
        try bytes.write(to: source)
        let second = try await store.save(source)
        let reopened = AudioRecoveryStore(root: directory)
        #expect(try await reopened.latest() == second)
        #expect(try Data(contentsOf: second.url) == bytes)
        let third = try await reopened.save(source)
        #expect(try await reopened.latest() == third)
    }

    @Test func correctedClockRestoresOriginalDeadlineForAnOpenSession() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let savedAt = Date().addingTimeInterval(-1)
        let first = try await AudioRecoveryStore(root: directory, now: { savedAt }).save(source)
        let rollback = AudioRecoveryStore(root: directory, now: { savedAt.addingTimeInterval(-90_000) })
        let cached = try #require(try await rollback.latest())
        #expect(cached.createdAt == first.createdAt)
        #expect(cached.expiresAt == first.expiresAt)
        try await AudioRecoveryStore(root: directory, now: { savedAt.addingTimeInterval(-1) }).purgeExpired()
        #expect(try await AudioRecoveryStore(root: directory).latest() == first)
    }

    @Test(arguments: ["audio.wav", "metadata.json"])
    func lockedPreviousFilePreservesBothOriginalFiles(name: String) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let store = AudioRecoveryStore(root: directory)
        let first = try await store.save(source)
        let original = try Data(contentsOf: source)
        let locked = first.url.deletingLastPathComponent().appendingPathComponent(name)
        try await store.checkReplacement(of: first.id)
        try Data("new audio".utf8).write(to: source)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        await #expect(throws: (any Error).self) { try await store.save(source) }
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        #expect(try await AudioRecoveryStore(root: directory).latest() == first)
        #expect(try Data(contentsOf: first.url) == original)
    }

    @Test(arguments: [300.0, 301.0, 3_600.0, 90_000.0])
    func clockCorrectionDoesNotDestroyUnexpiredRecording(rollback: TimeInterval) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryClock()
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory, now: clock.now).save(source)
        clock.advance(-rollback)
        let reopened = AudioRecoveryStore(root: directory, now: clock.now)
        try await reopened.purgeExpired()
        #expect(try await reopened.latest()?.id == first.id)
        clock.advance(rollback + 1)
        let corrected = AudioRecoveryStore(root: directory, now: clock.now)
        #expect(try await corrected.latest() == first)
        clock.advance(86_399)
        #expect(try await corrected.latest() == nil)
    }

    @Test(arguments: [86_400.0, 86_699.0, 86_700.0, 86_701.0, 172_800.0])
    func persistentClockRollbackDoesNotRenewRetentionOnEachOpen(rollback: TimeInterval) async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryClock()
        let directory = root.appendingPathComponent("recovery")
        func open(elapsed: TimeInterval) -> AudioRecoveryStore {
            AudioRecoveryStore(root: directory, now: clock.now, uptime: { 1_000 + elapsed })
        }
        let first = try await open(elapsed: 0).save(source)
        clock.advance(-rollback)
        let restored = try #require(try await open(elapsed: 0).latest())
        #expect(restored.id == first.id)
        #expect(restored.createdAt == first.createdAt)
        #expect(restored.expirationDate(at: clock.now(), uptime: 1_000) == clock.now().addingTimeInterval(86_400))
        // Advance elapsed time as well as the calendar. Changing the calendar alone is a correction.
        for hour in 1...23 {
            clock.advance(3_600)
            #expect(try await open(elapsed: TimeInterval(hour * 3_600)).latest() == restored)
        }
        clock.advance(3_599)
        #expect(try await open(elapsed: 86_399).latest() == restored)
        #expect(FileManager.default.fileExists(atPath: first.url.path))
        clock.advance(1)
        #expect(try await open(elapsed: 86_400).latest() == nil)
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
        #expect(try await open(elapsed: 86_401).latest() == nil)
    }

    @Test func elapsedTimeBoundsRetentionEvenWhenWallClockCatchesUp() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let start = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
        let saved = try await AudioRecoveryStore(root: directory).save(source)
        let reopened = try #require(try await AudioRecoveryStore(root: directory).latest())
        let wall = saved.createdAt.addingTimeInterval(3_600)
        for record in [saved, reopened] {
            #expect(record.expirationDate(at: wall, uptime: start + 86_399) > wall)
            #expect(record.expirationDate(at: wall, uptime: start + 86_401) <= wall)
            #expect(record.expirationDate(at: wall, uptime: 0) == saved.expiresAt)
        }
    }

    @Test func legacyMetadataStillRestoresWithOriginalExpiry() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let store = AudioRecoveryStore(root: root.appendingPathComponent("recovery"))
        let saved = try await store.save(source)
        let metadata = saved.url.deletingLastPathComponent().appendingPathComponent("metadata.json")
        let legacy: [String: Any] = ["id": saved.id.uuidString, "createdAt": saved.createdAt.timeIntervalSinceReferenceDate]
        try JSONSerialization.data(withJSONObject: legacy).write(to: metadata)
        let restored = try #require(try await store.latest())
        #expect(restored.id == saved.id)
        #expect(restored.expiresAt == saved.expiresAt)
        #expect(try Data(contentsOf: restored.url) == Data(contentsOf: source))
    }

    @Test func survivesNewStoreAndPreservesOriginalFile() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryClock()
        let directory = root.appendingPathComponent("recovery")
        let store = AudioRecoveryStore(root: directory, now: clock.now)
        let record = try await store.save(source)
        #expect(try Data(contentsOf: record.url) == Data(contentsOf: source))
        let restored = try await AudioRecoveryStore(root: directory, now: clock.now).latest()
        #expect(restored == record)
        let attributes = try FileManager.default.attributesOfItem(atPath: record.url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: record.url.deletingLastPathComponent().path)
        #expect((folder[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    @Test func cancellationBeforeMetadataCommitKeepsPreviousBytesOnRestart() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let first = try await AudioRecoveryStore(root: directory).save(source)
        let bytes = try Data(contentsOf: first.url)
        try Data("second".utf8).write(to: source)
        let storage = AudioRecoveryStore(root: directory, now: {
            withUnsafeCurrentTask { $0?.cancel() }
            return Date()
        })
        try await storage.checkReplacement(of: first.id)
        let save = Task { try await storage.save(source) }
        await #expect(throws: CancellationError.self) { try await save.value }
        #expect(try await AudioRecoveryStore(root: directory).latest() == first)
        #expect(try Data(contentsOf: first.url) == bytes)
    }

    @Test func expiryDoesNotExtendWhenRecordIsRestored() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryClock()
        let store = AudioRecoveryStore(root: root.appendingPathComponent("recovery"), now: clock.now)
        let record = try await store.save(source)
        clock.advance(86_399)
        #expect(try await store.latest() == record)
        clock.advance(1)
        #expect(try await store.latest() == nil)
        #expect(!FileManager.default.fileExists(atPath: record.url.path))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func onlyNewestRecordRemainsAndDiscardIsScopedByID() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let store = AudioRecoveryStore(root: root.appendingPathComponent("recovery"))
        let first = try await store.save(source)
        let second = try await store.save(source)
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
        try await store.discard(first.id)
        #expect(try await store.latest() == second)
        try await store.discard(second.id)
        #expect(try await store.latest() == nil)
    }

    @Test func corruptMetadataIsRemovedWithoutTouchingOtherFiles() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("recovery")
        let store = AudioRecoveryStore(root: directory)
        let record = try await store.save(source)
        let unrelated = directory.appendingPathComponent("notes.txt"); try Data("keep".utf8).write(to: unrelated)
        try Data("broken".utf8).write(to: record.url.deletingLastPathComponent().appendingPathComponent("metadata.json"))
        #expect(try await store.latest() == nil)
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "keep")
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func rejectsSymlinkSourceAndLinkedStorageRoot() async throws {
        let (root, source) = try recoveryFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let store = AudioRecoveryStore(root: root.appendingPathComponent("recovery"))
        await #expect(throws: (any Error).self) { try await store.save(link) }
        let linkedRoot = root.appendingPathComponent("linked-root")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        await #expect(throws: (any Error).self) {
            try await AudioRecoveryStore(root: linkedRoot).save(source)
        }
        #expect(FileManager.default.fileExists(atPath: source.path))
    }
}
