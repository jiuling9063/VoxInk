import Foundation

// This clock includes sleep and is unaffected by wall-clock adjustments.
private func continuousSeconds() -> TimeInterval {
    Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
}

private let currentBootID: UUID? = {
    var value = [CChar](repeating: 0, count: 37)
    var length = value.count
    guard sysctlbyname("kern.bootsessionuuid", &value, &length, nil, 0) == 0 else { return nil }
    return UUID(uuidString: String(decoding: value.prefix(36).map { UInt8(bitPattern: $0) }, as: UTF8.self))
}()

public struct RetainedAudio: Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let url: URL
    fileprivate var rollbackObservedAt: Date?
    fileprivate var savedUptime: TimeInterval?
    fileprivate var bootID: UUID?
    fileprivate var replacedIDs: [UUID]?
    fileprivate static let lifetime: TimeInterval = 86_400
    fileprivate static let clockTolerance: TimeInterval = 300
    public var expiresAt: Date { expirationDate(at: Date()) }
    public init(id: UUID, createdAt: Date, url: URL) { self.id = id; self.createdAt = createdAt; self.url = url }

    fileprivate func clockIsBehind(at instant: Date) -> Bool {
        createdAt.timeIntervalSince(instant) > Self.clockTolerance
    }

    func expirationDate(at instant: Date, uptime: TimeInterval = continuousSeconds()) -> Date {
        let original = createdAt.addingTimeInterval(Self.lifetime)
        // After a reboot the uptime difference can only underestimate the age.
        if let savedUptime, uptime - savedUptime >= Self.lifetime { return min(original, instant) }
        guard let rollbackObservedAt, clockIsBehind(at: instant) else { return original }
        if let bootID, bootID == currentBootID, let savedUptime, uptime >= savedUptime {
            // A corrected wall clock can cross a provisional deadline within seconds of saving.
            return instant.addingTimeInterval(Self.lifetime - (uptime - savedUptime))
        }
        return rollbackObservedAt.addingTimeInterval(Self.lifetime)
    }
}

public protocol AudioRecoveryStorage: Sendable {
    func checkReplacement(of id: UUID) async throws
    func save(_ source: URL) async throws -> RetainedAudio
    func latest() async throws -> RetainedAudio?
    func discard(_ id: UUID) async throws
    func purgeExpired() async throws
}

public extension AudioRecoveryStorage {
    func checkReplacement(of id: UUID) async throws {}
}

public actor AudioRecoveryStore: AudioRecoveryStorage {
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VoxInk/AudioRecovery", isDirectory: true)
    }
    private let root: URL
    private let now: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    private struct Metadata: Codable {
        let id: UUID
        let createdAt: Date
        var rollbackObservedAt: Date?
        var savedUptime: TimeInterval?
        var bootID: UUID?
        var replacedIDs: [UUID]?
        var byteCount: Int64?

        @discardableResult func write(to url: URL) throws -> Data {
            let data = try JSONEncoder().encode(self)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return data
        }
    }
    public init(root: URL = AudioRecoveryStore.defaultRoot, now: @escaping @Sendable () -> Date = Date.init) {
        self.init(root: root, now: now, uptime: continuousSeconds)
    }

    init(root: URL, now: @escaping @Sendable () -> Date, uptime: @escaping @Sendable () -> TimeInterval) {
        self.root = root
        self.now = now
        self.uptime = uptime
    }

    public func checkReplacement(of id: UUID) async throws {
        try prepareRoot()
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        guard try manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory,
              manager.isDeletableFile(atPath: directory.path),
              try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .allSatisfy({ manager.isDeletableFile(atPath: $0.path) }) else { throw RecoveryError.invalidStorage }
    }

    public func save(_ source: URL) throws -> RetainedAudio {
        try Task.checkCancellation()
        try prepareRoot()
        guard source.isFileURL else { throw RecoveryError.invalidAudio }
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0, size <= 2_100_000 else {
            throw RecoveryError.invalidAudio
        }
        let id = UUID()
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent("audio.wav")
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            try Task.checkCancellation()
            let copied = try FileManager.default.attributesOfItem(atPath: destination.path)
            guard copied[.type] as? FileAttributeType == .typeRegular else { throw RecoveryError.invalidAudio }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let previous = try recordingDirectories().filter { $0.lastPathComponent != id.uuidString }
            guard previous.count <= 2 else { throw RecoveryError.invalidStorage }
            let createdAt = now()
            let metadata = directory.appendingPathComponent("metadata.json")
            // Until metadata is published an interrupted copy is not a recoverable recording.
            try Task.checkCancellation()
            var record = RetainedAudio(id: id, createdAt: createdAt, url: destination)
            record.savedUptime = uptime()
            record.bootID = currentBootID
            record.replacedIDs = previous.compactMap { UUID(uuidString: $0.lastPathComponent) }
            let published = try Metadata(
                id: id, createdAt: createdAt, savedUptime: record.savedUptime,
                bootID: record.bootID, replacedIDs: record.replacedIDs, byteCount: size
            ).write(to: metadata)
            for old in previous { try checkRetirement(in: old) }
            let committed = try FileManager.default.attributesOfItem(atPath: destination.path)
            guard committed[.type] as? FileAttributeType == .typeRegular,
                  (committed[.size] as? NSNumber)?.int64Value == size,
                  FileManager.default.contentsEqual(atPath: source.path, andPath: destination.path)
            else { throw RecoveryError.invalidAudio }
            let details = try FileManager.default.attributesOfItem(atPath: metadata.path)
            guard details[.type] as? FileAttributeType == .typeRegular,
                  (details[.size] as? NSNumber)?.intValue == published.count,
                  try Data(contentsOf: metadata) == published else { throw RecoveryError.invalidStorage }
            if let old = previous.first { try retirePreviousRecording(in: old) }
            // After the first unlink a second legacy copy can only be cleaned up best-effort.
            for old in previous.dropFirst() { try? retirePreviousRecording(in: old) }
            return record
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func checkRetirement(in directory: URL) throws {
        let manager = FileManager.default
        let files: [URL]
        do { files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return }
        for file in files {
            let attributes: [FileAttributeKey: Any]
            do { attributes = try manager.attributesOfItem(atPath: file.path) }
            catch CocoaError.fileReadNoSuchFile { continue }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.immutable] as? Bool != true, manager.isDeletableFile(atPath: file.path)
            else { throw RecoveryError.invalidStorage }
        }
    }

    private func retirePreviousRecording(in directory: URL) throws {
        let manager = FileManager.default
        // Unlink the audio before touching its metadata. If that fails, the old pair is intact.
        // After it succeeds the new recording must survive even if cleanup has to wait until startup.
        do { try manager.removeItem(at: directory.appendingPathComponent("audio.wav")) }
        catch CocoaError.fileNoSuchFile { /* Already removed since enumeration. */ }
        try? manager.removeItem(at: directory)
    }

    public func latest() throws -> RetainedAudio? {
        let records = try liveRecords()
        guard records.count > 1 else { return records.first }
        let ids = Set(records.map(\.id))
        let newer: RetainedAudio
        if let replacement = records.first(where: { ids.subtracting([$0.id]).isSubset(of: $0.replacedIDs ?? []) }) {
            newer = replacement
        } else if records.count == 2, let bootID = records[0].bootID, bootID == records[1].bootID,
                  let left = records[0].savedUptime, let right = records[1].savedUptime, left != right {
            newer = left > right ? records[0] : records[1]
        } else {
            // Legacy pairs have no reliable commit order. Leave both recoverable.
            return records.max { $0.createdAt < $1.createdAt }
        }
        for record in records where record.id != newer.id { try discard(record.id) }
        return newer
    }

    public func discard(_ id: UUID) throws {
        try prepareRoot()
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw RecoveryError.invalidStorage }
        try FileManager.default.removeItem(at: directory)
    }

    public func purgeExpired() throws {
        _ = try liveRecords()
    }

    private func liveRecords() throws -> [RetainedAudio] {
        try prepareRoot()
        let instant = now()
        var records: [RetainedAudio] = []
        for directory in try recordingDirectories() {
            do {
                if let record = try read(directory, at: instant) {
                    records.append(record)
                    continue
                }
            } catch {
                // Only remove known-invalid records. A transient I/O error must leave the pair intact.
                guard error is RecoveryError || error is DecodingError ||
                        (error as? CocoaError)?.code == .fileReadNoSuchFile else { throw error }
            }
            try FileManager.default.removeItem(at: directory)
        }
        return records
    }

    private func prepareRoot() throws {
        do { try ModelStorage.ensureDirectory(root) }
        catch { throw RecoveryError.invalidStorage }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var url = root; try url.setResourceValues(values)
    }

    private func recordingDirectories() throws -> [URL] {
        let manager = FileManager.default
        return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { url in
            guard UUID(uuidString: url.lastPathComponent) != nil,
                  try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory
            else { return false }
            do {
                _ = try manager.attributesOfItem(atPath: url.appendingPathComponent("audio.wav").path)
                return true
            } catch CocoaError.fileReadNoSuchFile {
                // Leftover metadata cannot represent a recording or block the next save.
                try? manager.removeItem(at: url)
                return false
            }
        }
    }

    private func read(_ directory: URL, at instant: Date) throws -> RetainedAudio? {
        let metadataURL = directory.appendingPathComponent("metadata.json")
        let metadataAttributes = try FileManager.default.attributesOfItem(atPath: metadataURL.path)
        guard metadataAttributes[.type] as? FileAttributeType == .typeRegular,
              (metadataAttributes[.size] as? NSNumber)?.int64Value ?? 0 < 4_096 else { throw RecoveryError.invalidStorage }
        var metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadataURL))
        guard metadata.id.uuidString == directory.lastPathComponent else { throw RecoveryError.invalidStorage }
        let audio = directory.appendingPathComponent("audio.wav")
        let attributes = try FileManager.default.attributesOfItem(atPath: audio.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0, size <= 2_100_000,
              metadata.byteCount == nil || metadata.byteCount == size else {
            throw RecoveryError.invalidAudio
        }
        // Bound retention while the clock is behind, without losing the original date on correction.
        var record = RetainedAudio(id: metadata.id, createdAt: metadata.createdAt, url: audio)
        record.savedUptime = metadata.savedUptime
        record.bootID = metadata.bootID
        record.replacedIDs = metadata.replacedIDs
        record.rollbackObservedAt = metadata.rollbackObservedAt
        guard record.expirationDate(at: instant, uptime: uptime()) > instant else { return nil }
        if instant >= record.createdAt {
            record.rollbackObservedAt = nil
        } else if record.clockIsBehind(at: instant) {
            record.rollbackObservedAt = min(metadata.rollbackObservedAt ?? instant, instant)
        }
        if metadata.rollbackObservedAt != record.rollbackObservedAt {
            metadata.rollbackObservedAt = record.rollbackObservedAt
            try metadata.write(to: metadataURL)
        }
        return record
    }

    public enum RecoveryError: Error { case invalidStorage, invalidAudio }
}
