import Foundation
import VoxInkCore

@MainActor public protocol AudioRecording: AnyObject {
    var isRecording: Bool { get }
    var lastRecordingReachedLimit: Bool { get }
    func requestPermission() async -> Bool
    func start() async throws
    func stop() async throws -> URL
    func sample() -> AudioCaptureSample
    func cancel()
    func finishPendingCleanup() async
}

extension AudioRecording {
    public var lastRecordingReachedLimit: Bool { false }
    public func finishPendingCleanup() async {}
}

extension AudioCapture: AudioRecording {}

public enum ShortcutMode: String, CaseIterable, Sendable {
    case holdToTalk
    case toggle

    public var title: String {
        switch self {
        case .holdToTalk: L("按住说话，松开写入")
        case .toggle: L("按一次开始，再按结束")
        }
    }
    public var instruction: String {
        switch self {
        case .holdToTalk: L("按住 ⌥ Space 录音，松开后识别并写入。")
        case .toggle: L("按 ⌥ Space 录音，再按结束并写入。")
        }
    }
}
