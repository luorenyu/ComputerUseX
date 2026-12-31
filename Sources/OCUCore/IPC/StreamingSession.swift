import Foundation

public enum StreamingSessionState: String, Codable, Sendable {
    case stopped
    case running
}

public struct StreamingSessionStatus: Codable, Equatable, Sendable {
    public let state: StreamingSessionState
    public let latestFrameSequence: UInt64?
    public let bufferedFrames: Int

    public init(state: StreamingSessionState, latestFrameSequence: UInt64?, bufferedFrames: Int) {
        self.state = state
        self.latestFrameSequence = latestFrameSequence
        self.bufferedFrames = bufferedFrames
    }
}

public final class StreamingSessionManager: @unchecked Sendable {
    public static let shared = StreamingSessionManager()
    private let lock = NSLock()
    private var state: StreamingSessionState = .stopped

    private init() {}

    public func start(interval: TimeInterval = 0.1, targetRect: ScreenRect? = nil,
                      pid: Int32? = nil, windowID: UInt32? = nil, windowOnly: Bool = true) {
        ScreenCaptureService.shared.startLiveFrameStream(interval: interval, targetRect: targetRect,
                                                          pid: pid, preferredWindowID: windowID,
                                                          windowOnly: windowOnly)
        lock.withLock { state = .running }
    }

    public func stop() {
        ScreenCaptureService.shared.stopLiveFrameStream()
        lock.withLock { state = .stopped }
    }

    public func status() -> StreamingSessionStatus {
        let current = lock.withLock { state }
        let latest = DesktopFrameStream.shared.buffer.latest
        return StreamingSessionStatus(state: current, latestFrameSequence: latest?.sequence,
                                      bufferedFrames: DesktopFrameStream.shared.buffer.count)
    }
}
