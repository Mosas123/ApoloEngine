import CoreMedia
import Foundation
import Synchronization

/// R6/APL-002 scaffold: feature configuration. Default is inert; phase 2b
/// wires it into LibavcodecAudioHost.
public struct PlaybackStabilityConfiguration: Sendable, Equatable {
    public var dedicatedDecodeQueueEnabled: Bool

    public init(dedicatedDecodeQueueEnabled: Bool = true) {
        self.dedicatedDecodeQueueEnabled = dedicatedDecodeQueueEnabled
    }

    /// Explicit rollback path for A/B or recovery.
    public static let inert = PlaybackStabilityConfiguration(
        dedicatedDecodeQueueEnabled: false
    )

    /// Default production configuration: dedicated decode queue enabled.
    public static let standard = PlaybackStabilityConfiguration()
}

/// Ownership wrapper for a decoded CMSampleBuffer crossing from the decode
/// queue to the host queue. The producer stops touching the box before enqueue.
final class PCMBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer

    init(_ buffer: CMSampleBuffer) {
        self.buffer = buffer
    }
}

/// Bounded SPSC ring between the future decode queue and the host queue.
/// Fixed allocation, no locks, no allocation after `init`; full pushes are
/// counted and rejected so decoded audio can never grow without bound.
final class DecodedBufferRing<Element: Sendable>: @unchecked Sendable {
    private let storage: UnsafeMutableBufferPointer<Element?>
    private let head = Atomic<UInt64>(0)
    private let tail = Atomic<UInt64>(0)
    private let droppedCount = Atomic<UInt64>(0)

    init(capacity: Int) {
        let actual = max(1, capacity)
        storage = UnsafeMutableBufferPointer<Element?>.allocate(capacity: actual)
        storage.initialize(repeating: nil)
    }

    deinit {
        storage.deinitialize()
        storage.deallocate()
    }

    var capacity: Int { storage.count }

    var count: Int {
        let headValue = head.load(ordering: .acquiring)
        let tailValue = tail.load(ordering: .acquiring)
        return Int(tailValue &- headValue)
    }

    var dropped: UInt64 { droppedCount.load(ordering: .acquiring) }
    var isEmpty: Bool { count == 0 }

    @discardableResult
    func tryEnqueue(_ element: Element) -> Bool {
        let tailValue = tail.load(ordering: .relaxed)
        let headValue = head.load(ordering: .acquiring)
        guard Int(tailValue &- headValue) < storage.count else {
            droppedCount.store(droppedCount.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
            return false
        }
        storage[Int(tailValue % UInt64(storage.count))] = element
        tail.store(tailValue &+ 1, ordering: .releasing)
        return true
    }

    func tryDequeue() -> Element? {
        let headValue = head.load(ordering: .relaxed)
        let tailValue = tail.load(ordering: .acquiring)
        guard headValue != tailValue else { return nil }
        let index = Int(headValue % UInt64(storage.count))
        let element = storage[index]
        storage[index] = nil
        head.store(headValue &+ 1, ordering: .releasing)
        return element
    }
}
