import Foundation
import Synchronization

/// R6.0 scaffold. Fixed-width boundary telemetry: no strings, no heap use
/// after the ring is created. It is not wired to the renderer yet.
public struct BoundaryRecord: Sendable, Equatable {
    public var schema: UInt16 = 2
    public var epoch: UInt64
    public var queueEntryID: UInt64
    public var outgoingID: UInt64
    public var incomingID: UInt64
    public var outgoingEndSample: Int64
    public var incomingStartSample: Int64
    public var gapSamples: Int64
    public var overlapSamples: Int64
    public var policy: BoundaryPolicy
    public var fallback: BoundaryFallback
    public var outgoingRate: UInt32
    public var incomingRate: UInt32
    public var outgoingChannels: UInt8
    public var incomingChannels: UInt8
    public var nccConfidence: Float
    public var nccRho: Float
    public var nccSign: Int8
    public var nccTauSamples: Int32
    public var gainReductionDB: Float
    public var truePeakBeforeDB: Float
    public var truePeakAfterDB: Float
    public var flags: BoundaryFlags

    public init(
        epoch: UInt64,
        queueEntryID: UInt64,
        outgoingID: UInt64,
        incomingID: UInt64,
        outgoingEndSample: Int64,
        incomingStartSample: Int64,
        policy: BoundaryPolicy,
        fallback: BoundaryFallback,
        outgoingRate: UInt32 = 0,
        incomingRate: UInt32 = 0,
        outgoingChannels: UInt8 = 0,
        incomingChannels: UInt8 = 0,
        nccConfidence: Float = 0,
        nccRho: Float = 0,
        nccSign: Int8 = 1,
        nccTauSamples: Int32 = 0,
        gainReductionDB: Float = 0,
        truePeakBeforeDB: Float = 0,
        truePeakAfterDB: Float = 0,
        flags: BoundaryFlags = []
    ) {
        self.epoch = epoch
        self.queueEntryID = queueEntryID
        self.outgoingID = outgoingID
        self.incomingID = incomingID
        self.outgoingEndSample = outgoingEndSample
        self.incomingStartSample = incomingStartSample
        self.gapSamples = incomingStartSample - outgoingEndSample
        self.overlapSamples = max(outgoingEndSample - incomingStartSample, 0)
        self.policy = policy
        self.fallback = fallback
        self.outgoingRate = outgoingRate
        self.incomingRate = incomingRate
        self.outgoingChannels = outgoingChannels
        self.incomingChannels = incomingChannels
        self.nccConfidence = nccConfidence
        self.nccRho = nccRho
        self.nccSign = nccSign
        self.nccTauSamples = nccTauSamples
        self.gainReductionDB = gainReductionDB
        self.truePeakBeforeDB = truePeakBeforeDB
        self.truePeakAfterDB = truePeakAfterDB
        self.flags = flags
    }
}

enum BoundaryIdentity {
    static func id(_ value: String?) -> UInt64 {
        guard let value, !value.isEmpty else { return 0 }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }
}

extension BoundaryRecord {
    static let empty = BoundaryRecord(
        epoch: 0,
        queueEntryID: 0,
        outgoingID: 0,
        incomingID: 0,
        outgoingEndSample: 0,
        incomingStartSample: 0,
        policy: .fallbackReload,
        fallback: .none
    )
}

public enum BoundaryPolicy: UInt8, Sendable {
    case albumExact = 0
    case emergencyMicrofade = 1
    case smartCrossfade = 2
    case correlatedUpgrade = 3
    case bitPerfectSwitch = 4
    case atmosFrameSwitch = 5
    case fallbackReload = 6
}

public enum BoundaryFallback: UInt8, Sendable {
    case none = 0
    case discontinuity = 1
    case nextNotReady = 2
    case sampleRateSwitch = 3
    case codecSwitch = 4
    case channelLayout = 5
    case lowCorrelation = 6
    case atmosPassthrough = 7
}

public struct BoundaryFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let reloadRequired = BoundaryFlags(rawValue: 1 << 0)
    public static let truePeakRequired = BoundaryFlags(rawValue: 1 << 1)
    public static let preparedNextSurvivedUpgrade = BoundaryFlags(rawValue: 1 << 2)
    public static let useNCC = BoundaryFlags(rawValue: 1 << 3)
    /// R6.2c-a: the plan asked for emergencyMicrofade DSP, but the current
    /// AVSampleBuffer renderer cannot modify the already-enqueued tail.
    public static let emergencyDSPUnavailable = BoundaryFlags(rawValue: 1 << 4)
    /// The record is advisory: the active handoff still uses G4, so the
    /// recorded policy was not applied. Set for reload/emergency decisions.
    public static let advisoryOnly = BoundaryFlags(rawValue: 1 << 5)
}

/// R6.1 SPSC ring: one producer and one consumer, fixed capacity, no locks
/// and no allocation after `init`. Both sides must use `tryPush`/`tryPop`
/// from their own thread only.
public final class BoundaryRecordRing: @unchecked Sendable {
    private let storage: UnsafeMutableBufferPointer<BoundaryRecord>
    private let head = Atomic<UInt64>(0)
    private let tail = Atomic<UInt64>(0)
    private let droppedCount = Atomic<UInt64>(0)

    public init(capacity: Int) {
        let actual = max(1, capacity)
        storage = UnsafeMutableBufferPointer<BoundaryRecord>.allocate(capacity: actual)
        storage.initialize(repeating: .empty)
    }

    deinit {
        storage.deinitialize()
        storage.deallocate()
    }

    public var capacity: Int { storage.count }

    public var count: Int {
        let headValue = head.load(ordering: .acquiring)
        let tailValue = tail.load(ordering: .acquiring)
        return Int(tailValue &- headValue)
    }

    public var dropped: UInt64 {
        droppedCount.load(ordering: .acquiring)
    }

    public var isEmpty: Bool { count == 0 }

    @discardableResult
    public func tryPush(_ record: BoundaryRecord) -> Bool {
        let tailValue = tail.load(ordering: .relaxed)
        let headValue = head.load(ordering: .acquiring)
        guard Int(tailValue &- headValue) < storage.count else {
            droppedCount.store(droppedCount.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
            return false
        }
        storage[Int(tailValue % UInt64(storage.count))] = record
        tail.store(tailValue &+ 1, ordering: .releasing)
        return true
    }

    public func tryPop() -> BoundaryRecord? {
        let headValue = head.load(ordering: .relaxed)
        let tailValue = tail.load(ordering: .acquiring)
        guard headValue != tailValue else { return nil }
        let record = storage[Int(headValue % UInt64(storage.count))]
        head.store(headValue &+ 1, ordering: .releasing)
        return record
    }
}

public protocol BoundaryRecordSink: Sendable {
    func record(_ record: BoundaryRecord)
}

/// Default sink: discards records and preserves G4 behavior.
public struct InertBoundaryRecordSink: BoundaryRecordSink {
    public init() {}
    public func record(_ record: BoundaryRecord) {}
}

/// R6.0 feature configuration. The default is inert: no production path reads
/// these values yet.
public struct GaplessTransitionConfiguration: Sendable, Equatable {
    public var pcmTransitionEnabled: Bool
    public var boundaryTelemetryEnabled: Bool

    public init(
        pcmTransitionEnabled: Bool = false,
        boundaryTelemetryEnabled: Bool = false
    ) {
        self.pcmTransitionEnabled = pcmTransitionEnabled
        self.boundaryTelemetryEnabled = boundaryTelemetryEnabled
    }

    public static let inert = GaplessTransitionConfiguration()
}
