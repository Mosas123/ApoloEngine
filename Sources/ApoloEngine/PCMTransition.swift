import Foundation
import Synchronization

/// R6.1b: one explicitly supported PCM format. Feature-flagged off by default;
/// nothing in the playback path reads this yet.
public struct PCMTransitionFormat: Sendable, Equatable {
    public let sampleRate: Int
    public let channels: Int

    public init(sampleRate: Int, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public static let stereo48k = PCMTransitionFormat(sampleRate: 48_000, channels: 2)

    public var isValid: Bool {
        sampleRate > 0 && channels > 0
    }
}

/// Fixed-capacity interleaved Float32 ring. One producer and one consumer;
/// no locks and no allocation after `init`.
public final class PCMTransitionRing: @unchecked Sendable {
    public let format: PCMTransitionFormat
    public let capacityFrames: Int
    private let storage: UnsafeMutableBufferPointer<Float>
    private let head = Atomic<UInt64>(0)
    private let tail = Atomic<UInt64>(0)

    public init(format: PCMTransitionFormat, capacityFrames: Int) {
        precondition(format.isValid, "invalid PCM format")
        self.format = format
        self.capacityFrames = max(1, capacityFrames)
        storage = UnsafeMutableBufferPointer<Float>.allocate(
            capacity: self.capacityFrames * format.channels
        )
        storage.initialize(repeating: 0)
    }

    deinit {
        storage.deinitialize()
        storage.deallocate()
    }

    public var countFrames: Int {
        let headValue = head.load(ordering: .acquiring)
        let tailValue = tail.load(ordering: .acquiring)
        return Int(tailValue &- headValue)
    }

    public var isEmpty: Bool { countFrames == 0 }

    /// Writes as many whole frames as fit. Returns frames written.
    @discardableResult
    public func tryWrite(_ frames: UnsafeBufferPointer<Float>) -> Int {
        let channels = format.channels
        guard !frames.isEmpty, frames.count % channels == 0 else { return 0 }
        let requested = frames.count / channels
        let tailValue = tail.load(ordering: .relaxed)
        let headValue = head.load(ordering: .acquiring)
        let free = capacityFrames - Int(tailValue &- headValue)
        let writeFrames = min(requested, max(free, 0))
        guard writeFrames > 0 else { return 0 }

        for frame in 0 ..< writeFrames {
            let destination = Int((tailValue &+ UInt64(frame)) % UInt64(capacityFrames))
            let source = frame * channels
            for channel in 0 ..< channels {
                storage[destination * channels + channel] = frames[source + channel]
            }
        }
        tail.store(tailValue &+ UInt64(writeFrames), ordering: .releasing)
        return writeFrames
    }

    /// Reads whole frames into `destination`. Returns frames read.
    @discardableResult
    public func tryRead(
        into destination: UnsafeMutableBufferPointer<Float>,
        maxFrames: Int
    ) -> Int {
        let channels = format.channels
        guard maxFrames > 0, destination.count >= maxFrames * channels else { return 0 }
        let headValue = head.load(ordering: .relaxed)
        let tailValue = tail.load(ordering: .acquiring)
        let available = Int(tailValue &- headValue)
        let readFrames = min(maxFrames, max(available, 0))
        guard readFrames > 0 else { return 0 }

        for frame in 0 ..< readFrames {
            let source = Int((headValue &+ UInt64(frame)) % UInt64(capacityFrames))
            let destinationIndex = frame * channels
            for channel in 0 ..< channels {
                destination[destinationIndex + channel] = storage[source * channels + channel]
            }
        }
        head.store(headValue &+ UInt64(readFrames), ordering: .releasing)
        return readFrames
    }
}

/// R6.1b reference mixer for the explicit PCM format. Preallocated output;
/// no allocation in `mix`.
public enum PCMTransitionMixer {
    public static func normalizedGains(
        progress: Float,
        correlation: Float,
        epsilon: Float = 1e-12
    ) -> (a: Float, b: Float)? {
        guard progress >= 0, progress <= 1,
              correlation >= -1, correlation <= 1,
              epsilon > 0 else { return nil }
        let a = Float(cos((Double.pi / 2.0) * Double(progress)))
        let b = Float(sin((Double.pi / 2.0) * Double(progress)))
        let denominator = sqrt(max(
            a * a + b * b + 2 * correlation * a * b,
            epsilon
        ))
        guard denominator > 0 else { return nil }
        return (a / denominator, b / denominator)
    }

    /// Interleaved PCM. Returns false without writing if sizes or format are
    /// incompatible.
    @discardableResult
    public static func mix(
        outgoing: UnsafeBufferPointer<Float>,
        incoming: UnsafeBufferPointer<Float>,
        into output: UnsafeMutableBufferPointer<Float>,
        format: PCMTransitionFormat,
        progress: Float,
        correlation: Float,
        polarityIncoming: Float = 1
    ) -> Bool {
        guard format.isValid,
              outgoing.count == incoming.count,
              output.count == outgoing.count,
              output.count % format.channels == 0,
              let gains = normalizedGains(
                  progress: progress,
                  correlation: correlation
              ) else { return false }

        for index in 0 ..< output.count {
            output[index] = gains.a * outgoing[index]
                + gains.b * polarityIncoming * incoming[index]
        }
        return true
    }
}
