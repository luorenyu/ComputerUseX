import Foundation
import CoreGraphics

/// A timestamped desktop frame. Frames are intentionally ephemeral: the stream
/// keeps only a bounded in-memory window and never persists pixels to disk.
public struct DesktopFrame: @unchecked Sendable {
    public let sequence: UInt64
    public let timestamp: ContinuousClock.Instant
    public let image: CGImage
    public let bounds: ScreenRect
    public let scaleFactor: Double

    public init(sequence: UInt64, timestamp: ContinuousClock.Instant = .now,
                image: CGImage, bounds: ScreenRect, scaleFactor: Double) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.image = image
        self.bounds = bounds
        self.scaleFactor = scaleFactor
    }
}

public struct FrameTransition: Sendable, Equatable {
    public let previousSequence: UInt64
    public let currentSequence: UInt64
    public let elapsedMilliseconds: Double
    public let changed: Bool
    public let isAnimating: Bool

    public init(previousSequence: UInt64, currentSequence: UInt64,
                elapsedMilliseconds: Double, changed: Bool, isAnimating: Bool) {
        self.previousSequence = previousSequence
        self.currentSequence = currentSequence
        self.elapsedMilliseconds = elapsedMilliseconds
        self.changed = changed
        self.isAnimating = isAnimating
    }
}

/// Bounded, lock-based frame buffer suitable for a capture callback and a
/// model/verification consumer running on different queues.
public final class FrameRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var frames: [DesktopFrame] = []
    private var nextSequence: UInt64 = 1

    public init(capacity: Int = 8) {
        self.capacity = max(2, capacity)
        frames.reserveCapacity(max(2, capacity))
    }

    @discardableResult
    public func append(image: CGImage, bounds: ScreenRect, scaleFactor: Double,
                       timestamp: ContinuousClock.Instant = .now) -> DesktopFrame {
        lock.lock(); defer { lock.unlock() }
        let frame = DesktopFrame(sequence: nextSequence, timestamp: timestamp,
                                 image: image, bounds: bounds, scaleFactor: scaleFactor)
        nextSequence &+= 1
        frames.append(frame)
        if frames.count > capacity { frames.removeFirst(frames.count - capacity) }
        return frame
    }

    public var latest: DesktopFrame? { lock.withLock { frames.last } }
    public var count: Int { lock.withLock { frames.count } }

    public func frame(before sequence: UInt64) -> DesktopFrame? {
        lock.withLock { frames.last(where: { $0.sequence < sequence }) }
    }

    public func removeAll() { lock.withLock { frames.removeAll(keepingCapacity: true) } }
}

/// Cheap change detection for the hot path. It samples a small grayscale grid
/// rather than encoding PNGs or invoking OCR after every action.
public enum FrameDiffEngine {
    public static func transition(from previous: DesktopFrame, to current: DesktopFrame,
                                  threshold: Double = 0.025) -> FrameTransition {
        let score = differenceScore(previous.image, current.image)
        let elapsed = Double(current.timestamp.duration(to: previous.timestamp).components.attoseconds) / 1e15
            + Double(current.timestamp.duration(to: previous.timestamp).components.seconds) * 1000
        return FrameTransition(previousSequence: previous.sequence, currentSequence: current.sequence,
                               elapsedMilliseconds: abs(elapsed), changed: score >= threshold,
                               isAnimating: score >= threshold * 0.35 && score < threshold * 3.0)
    }

    public static func differenceScore(_ lhs: CGImage, _ rhs: CGImage, grid: Int = 12) -> Double {
        guard lhs.width > 0, lhs.height > 0, rhs.width > 0, rhs.height > 0 else { return 1 }
        let size = 32
        guard let a = sample(lh: lhs, size: size), let b = sample(lh: rhs, size: size) else { return 1 }
        var total = 0
        for index in 0..<min(a.count, b.count) { total += abs(Int(a[index]) - Int(b[index])) }
        return Double(total) / Double(max(1, min(a.count, b.count) * 255))
    }

    private static func sample(lh image: CGImage, size: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: size * size)
        guard let ctx = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pixels
    }
}

public final class DesktopFrameStream: @unchecked Sendable {
    public static let shared = DesktopFrameStream()
    public let buffer: FrameRingBuffer
    private let stateLock = NSLock()
    private var running = false
    private var timer: DispatchSourceTimer?
    private let captureQueue = DispatchQueue(label: "org.computerusex.desktop-frame-stream", qos: .userInitiated)

    public init(capacity: Int = 8) { buffer = FrameRingBuffer(capacity: capacity) }
    public func start() { stateLock.withLock { running = true } }
    public func stop() {
        let oldTimer = stateLock.withLock { () -> DispatchSourceTimer? in
            running = false
            let timer = self.timer
            self.timer = nil
            return timer
        }
        oldTimer?.cancel()
        buffer.removeAll()
    }
    public var isRunning: Bool { stateLock.withLock { running } }
    @discardableResult
    public func ingest(image: CGImage, bounds: ScreenRect, scaleFactor: Double) -> DesktopFrame? {
        guard isRunning else { return nil }
        return buffer.append(image: image, bounds: bounds, scaleFactor: scaleFactor)
    }

    /// Starts a bounded-rate capture loop. The closure should return one
    /// desktop image and its logical bounds; failures are ignored for that
    /// tick so a transient TCC/window error does not kill the stream.
    public func startContinuous(interval: TimeInterval = 0.1,
                                capture: @escaping @Sendable () throws -> (image: CGImage, bounds: ScreenRect, scaleFactor: Double)) {
        stop()
        start()
        let timer = DispatchSource.makeTimerSource(queue: captureQueue)
        timer.schedule(deadline: .now(), repeating: max(0.033, interval), leeway: .milliseconds(8))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            guard let result = try? capture() else { return }
            _ = self.ingest(image: result.image, bounds: result.bounds, scaleFactor: result.scaleFactor)
        }
        stateLock.withLock { self.timer = timer }
        timer.resume()
    }

    public func transition(from sequence: UInt64, threshold: Double = 0.025) -> FrameTransition? {
        guard let previous = buffer.frame(before: sequence), let current = buffer.latest,
              current.sequence > sequence else { return nil }
        return FrameDiffEngine.transition(from: previous, to: current, threshold: threshold)
    }
}
