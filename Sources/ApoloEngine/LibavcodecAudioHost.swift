import AudioToolbox
import AVFoundation
import CoreMedia
import CryptoKit
import Foundation

/// Handoff box for a decoder opened off the host queue. The box is
/// `@unchecked Sendable` because ownership moves: the preload queue finishes
/// `open`, then the host queue is the only consumer (first read and playback).
private final class DecoderPreload: @unchecked Sendable {
    let decoder = AudioDecoder()
    let track: ApoloTrack
    let token: FiniteReadCancellation
    let generation: UInt64
    let diagnostics: AudioDiagnostics
    let configuration: URLSessionConfiguration

    init(
        track: ApoloTrack,
        token: FiniteReadCancellation,
        generation: UInt64,
        diagnostics: AudioDiagnostics,
        configuration: URLSessionConfiguration,
        equalizer: EqualizerSettings,
        limiterEnabled: Bool,
        gainDB: Double
    ) {
        self.track = track
        self.token = token
        self.generation = generation
        self.diagnostics = diagnostics
        self.configuration = configuration
        decoder.processingSettings = equalizer
        decoder.limiterEnabled = limiterEnabled
        decoder.trackGainDB = gainDB
    }
}

/// One finite host lifetime, with distinct active and reserved source tokens.
/// Registry lock protects identity only; cancellation and all I/O happen outside.
final class FiniteSuccessorLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var active: FiniteReadCancellation?
    private var pending: FiniteReadCancellation?
    private var invalidated = false

    init(initial: FiniteReadCancellation) { active = initial }

    func reserve() -> FiniteReadCancellation? {
        lock.lock()
        guard !invalidated else { lock.unlock(); return nil }
        let old = pending
        let fresh = FiniteReadCancellation(prefetchEnabled: active?.prefetchEnabled == true,
                                           boundedReceiveEnabled: active?.boundedReceiveEnabled == true,
                                           expandedPrefetch: active?.expandedPrefetch == true)
        pending = fresh
        lock.unlock()
        old?.cancel()
        return fresh
    }

    func isPending(_ token: FiniteReadCancellation) -> Bool {
        lock.lock()
        let matches = !invalidated && pending === token
        lock.unlock()
        return matches && !token.isCancelled
    }

    func isCurrent(_ token: FiniteReadCancellation) -> Bool {
        lock.lock()
        let matches = !invalidated && active === token
        lock.unlock()
        return matches && !token.isCancelled
    }

    // Experimental final publication fence. The body must be a bounded
    // synchronous commit, never decoding, cleanup, diagnostics or callbacks.
    // Registry retirement and token cancellation both linearize against it.
    fileprivate func commitCurrent(_ token: FiniteReadCancellation, _ body: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, active === token, token.beginActive() else { return false }
        defer { token.endActive() }
        body()
        return true
    }

    func promote(_ token: FiniteReadCancellation) -> Bool {
        lock.lock()
        guard !invalidated, pending === token else { lock.unlock(); return false }
        let old = active
        active = token
        pending = nil
        lock.unlock()
        old?.cancel()
        return !token.isCancelled
    }

    func discard(_ token: FiniteReadCancellation) {
        lock.lock()
        if pending === token { pending = nil }
        lock.unlock()
        token.cancel()
    }

    func clearPending() {
        lock.lock()
        let old = pending
        pending = nil
        lock.unlock()
        old?.cancel()
    }

    // Retire publication identity immediately, but transfer the potentially
    // blocking token cancellation to the caller. No external work in lock.
    func takeRetiredTokens() -> (FiniteReadCancellation?, FiniteReadCancellation?) {
        lock.lock()
        defer { lock.unlock() }
        invalidated = true
        let tokens = (active, pending)
        active = nil
        pending = nil
        return tokens
    }

    func invalidate() {
        let (old, reserved) = takeRetiredTokens()
        old?.cancel()
        reserved?.cancel()
    }
}

struct FinitePublicationStamp: Sendable {
    let lifetime: FiniteSuccessorLifetime
    let token: FiniteReadCancellation
    var isCurrent: Bool { lifetime.isCurrent(token) }
}

// Experimental ownership increment, not connected to the active host.
// The file and decoder move together; no decoder is exposed to callers.
final class FiniteDecoderLease: @unchecked Sendable {
    // Bounded, sequential PCM proof. Hash raw interleaved Float32 bytes,
    // independent of buffer partitioning. Caller must append only committed PCM.
    struct OriginProof {
        private var hash = SHA256()
        private(set) var frames: Int64 = 0
        let rate: Int32

        init(rate: Int32) { self.rate = rate }

        mutating func append(_ buffer: CMSampleBuffer) -> Bool {
            let count = Int64(CMSampleBufferGetNumSamples(buffer))
            guard [44_100, 48_000].contains(rate), count > 0,
                  count <= 1_048_576 - frames,
                  let description = CMSampleBufferGetFormatDescription(buffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  asbd.pointee.mSampleRate == Double(rate),
                  asbd.pointee.mChannelsPerFrame == 2,
                  asbd.pointee.mFormatID == kAudioFormatLinearPCM,
                  asbd.pointee.mBytesPerFrame == 8,
                  asbd.pointee.mFramesPerPacket == 1,
                  asbd.pointee.mBitsPerChannel == 32,
                  asbd.pointee.mFormatFlags == (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked),
                  CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                CMTime(value: frames, timescale: rate)) == 0,
                  let block = CMSampleBufferGetDataBuffer(buffer),
                  CMBlockBufferGetDataLength(block) == Int(count) * 8 else { return false }
            var bytes = Data(count: Int(count) * 8)
            let status = bytes.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count,
                                           destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { return false }
            hash.update(data: bytes)
            frames += count
            return true
        }

        func digest() -> Data {
            var copy = hash
            return Data(copy.finalize())
        }
    }

    struct CommittedPrefix: Sendable {
        let stamp: FinitePublicationStamp
        let epoch: UInt64
        let frames: Int64
        let rate: Int32
        let digest: Data
    }

    final class PublicationFence: @unchecked Sendable {
        private let lock = NSLock()
        private let stamp: FinitePublicationStamp
        private let epoch: UInt64
        private let rate: Int32
        private var frontier: Int64
        private var retired = false

        init(stamp: FinitePublicationStamp, epoch: UInt64, rate: Int32, boundary: Int64) {
            self.stamp = stamp
            self.epoch = epoch
            self.rate = rate
            frontier = boundary
        }

        // Only on the consuming queue. The submit closure is the actual
        // synchronous enqueue boundary, not a reservation to enqueue later.
        // Never reenter this fence, lifetime or token from submit.
        @discardableResult
        func commit(_ buffer: CMSampleBuffer, stamp consumer: FinitePublicationStamp,
                    epoch: UInt64, submit: (CMSampleBuffer) -> Void) -> Bool {
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            let frames = Int64(CMSampleBufferGetNumSamples(buffer))
            guard let description = CMSampleBufferGetFormatDescription(buffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  asbd.pointee.mSampleRate == Double(rate),
                  asbd.pointee.mChannelsPerFrame == 2,
                  asbd.pointee.mFormatID == kAudioFormatLinearPCM,
                  asbd.pointee.mBytesPerFrame == 8,
                  asbd.pointee.mFramesPerPacket == 1,
                  asbd.pointee.mBitsPerChannel == 32,
                  asbd.pointee.mFormatFlags == (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked),
                  [44_100, 48_000].contains(rate), frames > 0 else { return false }
            guard lock.try() else { return false }
            defer { lock.unlock() }
            guard !retired, stamp.lifetime === consumer.lifetime, stamp.token === consumer.token,
                  self.epoch == epoch, frontier >= 0,
                  CMTimeCompare(pts, CMTime(value: frontier, timescale: rate)) == 0 else { return false }
            let (next, overflow) = frontier.addingReportingOverflow(frames)
            guard !overflow else { return false }
            return stamp.lifetime.commitCurrent(stamp.token) {
                submit(buffer)
                frontier = next
            }
        }

        // Retirement of the local publication path; no decoder/file work.
        func retire() {
            lock.lock()
            retired = true
            lock.unlock()
        }
    }

    // One lifetime-scoped warmup, at most two immutable PCM descriptions.
    // No implicit retry, no waiting for CoreMedia, no global cache.
    final class FormatAvailability: @unchecked Sendable {
        private enum State {
            case idle, preparing, ready(AudioDecoder.ReplayPCMFormat, AudioDecoder.ReplayPCMFormat)
            case failed, retired
        }
        private let lock = NSLock()
        private var state: State = .idle
        private let queue = DispatchQueue(label: "com.apolo.engine.g22.formats", qos: .userInitiated)

        @discardableResult
        func start(completion: @escaping @Sendable (Bool) -> Void = { _ in }) -> Bool {
            guard lock.try() else { return false }
            guard case .idle = state else { lock.unlock(); return false }
            state = .preparing
            lock.unlock()
            queue.async {
                let first = try? AudioDecoder.ReplayPCMFormat(rate: 44_100)
                self.lock.lock()
                let stillPreparing: Bool
                if case .preparing = self.state { stillPreparing = true } else { stillPreparing = false }
                self.lock.unlock()
                guard stillPreparing else { completion(false); return }
                let second = first == nil ? nil : try? AudioDecoder.ReplayPCMFormat(rate: 48_000)
                self.lock.lock()
                var published = false
                if case .preparing = self.state {
                    if let first, let second {
                        self.state = .ready(first, second)
                        published = true
                    } else {
                        self.state = .failed
                    }
                }
                self.lock.unlock()
                completion(published)
            }
            return true
        }

        // A contended lock, missing rate, or not-ready state all fail closed.
        func readyFormat(rate: Int32) -> AudioDecoder.ReplayPCMFormat? {
            guard lock.try() else { return nil }
            defer { lock.unlock() }
            guard case let .ready(first, second) = state else { return nil }
            switch rate {
            case 44_100: return first
            case 48_000: return second
            default: return nil
            }
        }

        func retire() {
            lock.lock()
            let previous = state
            state = .retired
            lock.unlock()
            // Release descriptions outside the lock.
            withExtendedLifetime(previous) {}
        }
    }

    // Reservation remains live until the decoder and local file have closed.
    // A failed cleanup deliberately retains the slot rather than accumulating files.
    final class Slot: @unchecked Sendable {
        private let lock = NSLock()
        private var releaseAction: (@Sendable () -> Void)?

        init(release: @escaping @Sendable () -> Void) { releaseAction = release }

        func release() {
            lock.lock()
            let action = releaseAction
            releaseAction = nil
            lock.unlock()
            action?()
        }
    }

    final class Owner: @unchecked Sendable {
        private let lock = NSLock()
        private var decoder: AudioDecoder?
        private let file: FiniteSourceIdentity.LocalFileLease
        private let stamp: FinitePublicationStamp
        private let epoch: UInt64
        private var first: CMSampleBuffer?
        private var nextFrame: Int64
        private var failed = false
        private let slot: Slot?
        private let rate: Int32
        var localFileURL: URL { file.url }

        fileprivate init(decoder: AudioDecoder, file: FiniteSourceIdentity.LocalFileLease,
                         stamp: FinitePublicationStamp, epoch: UInt64,
                         first: CMSampleBuffer, boundary: Int64, rate: Int32, slot: Slot?) {
            self.decoder = decoder
            self.file = file
            self.stamp = stamp
            self.epoch = epoch
            self.first = first
            self.nextFrame = boundary
            self.rate = rate
            self.slot = slot
        }

        // Call on the consuming decoder queue. A concurrent read fails closed;
        // retirement during native decoding is checked again before returning PCM.
        func read(stamp consumer: FinitePublicationStamp, epoch: UInt64) throws -> CMSampleBuffer? {
            guard lock.try() else { throw ApoloError.readFailed(code: -5) }
            defer { lock.unlock() }
            guard stamp.lifetime === consumer.lifetime, stamp.token === consumer.token,
                  self.epoch == epoch, stamp.isCurrent, !failed, let decoder else { throw CancellationError() }
            let buffer: CMSampleBuffer?
            if let initial = first {
                first = nil
                buffer = initial
            } else {
                do { buffer = try decoder.readNextBuffer() }
                catch { failed = true; throw error }
            }
            guard stamp.isCurrent else { failed = true; throw CancellationError() }
            guard let buffer else { return nil }
            let frames = Int64(CMSampleBufferGetNumSamples(buffer))
            guard frames > 0, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                            CMTime(value: nextFrame, timescale: rate)) == 0 else {
                failed = true
                throw ApoloError.readFailed(code: -5)
            }
            nextFrame += frames
            return buffer
        }

        // Only call on a worker/owner queue, never the UI or cancellation path.
        func close() throws {
            lock.lock()
            defer { lock.unlock() }
            decoder?.close()
            decoder = nil
            first = nil
            try file.close()
            slot?.release()
        }

        deinit { try? close() }
    }

    private let lock = NSLock()
    private var owner: Owner?
    private let stamp: FinitePublicationStamp
    private let epoch: UInt64
    private let boundary: Int64
    private let rate: Int32
    private let expires: DispatchTime

    private init(owner: Owner, stamp: FinitePublicationStamp, epoch: UInt64,
                 boundary: Int64, rate: Int32, expires: DispatchTime) {
        self.owner = owner
        self.stamp = stamp
        self.epoch = epoch
        self.boundary = boundary
        self.rate = rate
        self.expires = expires
    }

    // A bounded producer for the experimental lease. No work or completion
    // is performed under the admission lock. A native call cannot be preempted.
    final class Producer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.apolo.engine.g22.lease", qos: .userInitiated)
        private let lock = NSLock()
        private var busy = false
        private let availability: FormatAvailability?

        init(availability: FormatAvailability? = nil) { self.availability = availability }

        @discardableResult
        func submit(verified: FiniteSourceIdentity.IdentityObservation,
                    prefix: CommittedPrefix, deadline: DispatchTime,
                    completion: @escaping @Sendable (Result<FiniteDecoderLease, Error>) -> Void) -> Bool {
            submit(verified: verified, stamp: prefix.stamp, epoch: prefix.epoch,
                   boundary: prefix.frames, rate: prefix.rate, deadline: deadline,
                   expectedPrefixDigest: prefix.digest, completion: completion)
        }

        @discardableResult
        func submit(verified: FiniteSourceIdentity.IdentityObservation,
                    stamp: FinitePublicationStamp, epoch: UInt64, boundary: Int64,
                    rate: Int32, deadline: DispatchTime, expectedPrefixDigest: Data? = nil,
                    completion: @escaping @Sendable (Result<FiniteDecoderLease, Error>) -> Void) -> Bool {
            let limit = min(deadline, DispatchTime.now() + 2)
            guard stamp.isCurrent, DispatchTime.now() < limit,
                  [44_100, 48_000].contains(rate), boundary >= 0, boundary <= 1_048_576,
                  lock.try() else { return false }
            guard !busy else { lock.unlock(); return false }
            let format: AudioDecoder.ReplayPCMFormat?
            if let availability {
                guard let ready = availability.readyFormat(rate: rate) else {
                    lock.unlock()
                    return false
                }
                format = ready
            } else {
                format = nil
            }
            busy = true
            lock.unlock()
            let slot = Slot { [self] in
                lock.lock()
                busy = false
                lock.unlock()
            }
            queue.async {
                let result = Result {
                    try FiniteDecoderLease.prepare(verified: verified, stamp: stamp, epoch: epoch,
                                                   boundary: boundary, rate: rate, deadline: limit,
                                                   precreatedFormat: format, slot: slot,
                                                   expectedPrefixDigest: expectedPrefixDigest)
                }
                // Preparation releases the reservation only when cleanup has
                // completed. On success the owner retains it until close.
                completion(result)
            }
            return true
        }
    }

    // Synchronous preparation ONLY on a dedicated worker. No active host call.
    static func prepare(verified: FiniteSourceIdentity.IdentityObservation,
                        stamp: FinitePublicationStamp, epoch: UInt64, boundary: Int64,
                        rate: Int32, deadline: DispatchTime,
                        precreatedFormat: AudioDecoder.ReplayPCMFormat? = nil,
                        slot: Slot? = nil, expectedPrefixDigest: Data? = nil) throws -> FiniteDecoderLease {
        let limit = min(deadline, DispatchTime.now() + 2)
        func check() throws {
            guard stamp.isCurrent, DispatchTime.now() < limit else { throw CancellationError() }
        }
        guard [44_100, 48_000].contains(rate), boundary >= 0, boundary <= 1_048_576,
              expectedPrefixDigest == nil || (boundary > 0 && expectedPrefixDigest?.count == 32),
              precreatedFormat == nil || precreatedFormat?.rate == rate else {
            slot?.release()
            throw ApoloError.unsupportedFormat
        }
        do { try check() } catch { slot?.release(); throw error }
        let file: FiniteSourceIdentity.LocalFileLease
        do {
            file = try FiniteSourceIdentity.leaseVerifiedLocalFile(verified, ext: "flac", cancellation: stamp.token)
        } catch let error as FiniteSourceIdentity.LeaseCleanupFailure {
            // Uncertain deletion: leave the producer blocked and preserve provenance.
            throw error
        } catch {
            // No directory was acquired, or cleanup succeeded.
            slot?.release()
            throw error
        }
        let decoder = AudioDecoder()
        do {
            try check()
            decoder.processingSettings = .flat
            decoder.limiterEnabled = false
            decoder.trackGainDB = 0
            let source = try OpenedSource.open(url: file.url)
            defer { source.close() }
            try check()
            guard source.info.audioTracks.first?.sampleRate == Int(rate),
                  source.info.audioTracks.first?.channels == 2,
                  source.info.audioTracks.first?.codec == "flac" else { throw ApoloError.unsupportedFormat }
            try decoder.adopt(source)
            decoder.replayPCMFormat = precreatedFormat
            var replayed: Int64 = 0
            var proof = OriginProof(rate: rate)
            for _ in 0..<1024 {
                try check()
                let next = try decoder.readNextBuffer()
                try check()
                guard let buffer = next else { throw ApoloError.readFailed(code: -5) }
                let frames = Int64(CMSampleBufferGetNumSamples(buffer))
                guard frames > 0, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                                CMTime(value: replayed, timescale: rate)) == 0 else {
                    throw ApoloError.readFailed(code: -5)
                }
                if replayed == boundary {
                    if let expectedPrefixDigest, proof.digest() != expectedPrefixDigest {
                        throw ApoloError.readFailed(code: -5)
                    }
                    let owner = Owner(decoder: decoder, file: file, stamp: stamp, epoch: epoch,
                                      first: buffer, boundary: boundary, rate: rate, slot: slot)
                    return FiniteDecoderLease(owner: owner, stamp: stamp, epoch: epoch,
                                              boundary: boundary, rate: rate, expires: limit)
                }
                guard frames <= boundary - replayed else { throw ApoloError.readFailed(code: -5) }
                if expectedPrefixDigest != nil, !proof.append(buffer) {
                    throw ApoloError.readFailed(code: -5)
                }
                replayed += frames
            }
            throw ApoloError.readFailed(code: -5)
        } catch {
            decoder.close()
            do { try file.close() }
            catch let cleanup {
                throw FiniteSourceIdentity.LeaseCleanupFailure(
                    directory: file.url.deletingLastPathComponent(), underlying: cleanup)
            }
            slot?.release()
            throw error
        }
    }

    // Inspect only the immutable path while the lease still owns resources.
    var localFileURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return owner?.localFileURL
    }

    // Explicit cancellation of an untaken lease. Must run on an owner/worker
    // queue, never a UI or cancellation callback. An already taken lease has
    // no authority over its owner.
    func abandon() throws {
        lock.lock()
        let value = owner
        owner = nil
        lock.unlock()
        try value?.close()
    }

    // Consume on every attempt. Rejected ownership is cleaned on the calling
    // worker queue; the active renderer must still enforce its enqueue fence.
    func take(stamp consumer: FinitePublicationStamp, epoch: UInt64, boundary: Int64,
              rate: Int32, deadline: DispatchTime) throws -> Owner? {
        lock.lock()
        let value = owner
        owner = nil
        lock.unlock()
        guard stamp.lifetime === consumer.lifetime, stamp.token === consumer.token,
              self.epoch == epoch, self.boundary == boundary, self.rate == rate,
              DispatchTime.now() < min(expires, deadline), stamp.isCurrent else {
            try value?.close()
            return nil
        }
        return value
    }
}

/// libavcodec -> `AVSampleBufferAudioRenderer` playback host.
///
/// The decoder and the renderer plumbing live on one serial queue; the public
/// methods only hop onto it. State and time callbacks are `@Sendable`, so the
/// caller can bounce them to the main actor.
struct FiniteSourceRenewal: Sendable {
    struct Location: Sendable {
        let url: URL
        let headers: [String: String]
    }

    // This identity belongs to the original asset, before resolving a new URL.
    let expectedLength: Int?
    let expectedDigest: Data?
    let resolve: @Sendable () async throws -> Location

    init(expectedLength: Int? = nil, expectedDigest: Data? = nil,
         resolve: @escaping @Sendable () async throws -> Location) {
        self.expectedLength = expectedLength
        self.expectedDigest = expectedDigest
        self.resolve = resolve
    }
}

/// B01 liveness contract: a playback state may only become `.playing` after
/// the timeline has started and the owner still wants to play. A play request
/// issued before the first PCM stays pending instead of claiming playback.
enum PlaybackLivenessPolicy {
    static func shouldPublishPlaying(hasPCM: Bool, wantsPlay: Bool, started: Bool) -> Bool {
        hasPCM && wantsPlay && started
    }
}

/// B19 terminal guard: an automatic renderer flush at or after the final
/// scheduled sample is end-of-stream, not a route loss. Repriming there can
/// fail during an interruption and turn a normal EOF into `.failed`.
enum RendererFlushPolicy {
    static let endMargin: TimeInterval = 0.5

    static func shouldReprime(clock: TimeInterval, timelineEnd: TimeInterval, didFinish: Bool) -> Bool {
        guard !didFinish else { return false }
        guard timelineEnd.isFinite, timelineEnd > 0, clock.isFinite else { return true }
        return clock < timelineEnd - endMargin
    }

    /// A flush at/after the final scheduled sample is end-of-stream. The host
    /// must publish `.finished` instead of leaving the clock running with no
    /// PCM, which makes the UI timer run past the track duration.
    static func shouldFinishAtEnd(
        clock: TimeInterval,
        timelineEnd: TimeInterval,
        didFinish: Bool
    ) -> Bool {
        guard !didFinish else { return false }
        guard timelineEnd.isFinite, timelineEnd > 0, clock.isFinite else { return false }
        return clock >= timelineEnd - endMargin
    }
}

final class LibavcodecAudioHost: @unchecked Sendable {
    private let audioOutput: any HostAudioOutput
    private let queue = DispatchQueue(
        label: "com.apolo.engine.audio",
        qos: .userInitiated
    )

    // Session identifiers are captured with every async callback. An old
    // decoder's queued state/time event must never overwrite a new station.
    private let onState: @Sendable (PlaybackState, UInt64, FinitePublicationStamp?) -> Void
    private let onTime: @Sendable (TimeInterval, UInt64, FinitePublicationStamp?) -> Void
    private let onTrackChange: @Sendable (ApoloTrack, UInt64, FinitePublicationStamp?) -> Void
    private let diagnostics: AudioDiagnostics
    private let epochLock = NSLock()
    private var playbackEpoch: UInt64 = 0
    private var publicationStamp: FinitePublicationStamp?
    private let submittedLock = NSLock()
    private var submittedLifetime: FiniteSuccessorLifetime?
    private var recoveredControlGeneration: UInt64 = 0

    private var decoder: AudioDecoder?
    // Explicit opt-in only; owned by the same serial renderer queue.
    private var recoveredOwner: FiniteDecoderLease.Owner?
    private var recoveredFence: FiniteDecoderLease.PublicationFence?
    private var recoveredSession = false
    private var recoveredFailed = false
    private var recoveredGeneration: UInt64?
    private var recoveredReplacementPlan: RecoveredReplacementPlan?
    private var recoveredReplacementPending = false
    private var recoveredCommittedFrames: Int64 = 0
    // Owner-queue only. Nil means sequential-from-origin recovery is ineligible.
    private var finiteCommittedOriginFrames: Int64? {
        didSet {
            if finiteCommittedOriginFrames == nil {
                firstCommittedPrefixObserver = nil
                tracksCommittedPrefix = false
                committedOriginProof = nil
                failedOriginRead = false
                committedOriginRecovery = nil
                finiteSourceRenewal = nil
                finiteRenewalTask?.cancel()
                finiteRenewalTask = nil
            }
        }
    }
    private var finiteSourceRenewal: FiniteSourceRenewal?
    private var finiteRenewalTask: Task<Void, Never>?
    private var failedOriginRead = false
    private var committedOriginRecovery: UUID?
    private var tracksCommittedPrefix = false
    private var committedOriginProof: FiniteDecoderLease.OriginProof?
    private var firstCommittedPrefixObserver: (@Sendable (FiniteDecoderLease.CommittedPrefix) -> Void)?

    // One-shot acceptance plan; never installed by the normal host load.
    private struct RecoveredReplacementPlan: Sendable {
        let verified: FiniteSourceIdentity.IdentityObservation
        let rate: Int32
        let formats: FiniteDecoderLease.FormatAvailability
        let reject: Bool
    }
    // Owned only on the decoder queue; the engine may cancel the token,
    // never the decoder or AVIO context, from its main actor.
    private var finiteCancellation: FiniteReadCancellation?
    private var finiteLifetime: FiniteSuccessorLifetime?
    private var finiteConfiguration: URLSessionConfiguration = .default
    private var awaitingSuccessorPCM = false
    // Internal acceptance seam. Queue-owned, nil in normal playback.
    private var finiteCommitObserver: (@Sendable (CMSampleBuffer, UInt64) -> Void)?
    private var timeObserver: Any?
    private var automaticFlushObserver: NSObjectProtocol?
    // A route flush can leave the timebase playing without any enqueued PCM.
    // If headphones were removed, wait for a deliberate Play before using
    // the built-in speaker rather than defeating Trop's privacy pause.
    private var lastPCMRouteWasExternal = false
    private var awaitingManualRouteRecovery = false
    private var requesting = false
    private var started = false
    private var isLive = false
    private var didFinish = false
    private let wantsToPlayLock = NSLock()
    private var storedWantsToPlay = false
    private var wantsToPlay: Bool {
        get {
            wantsToPlayLock.lock()
            defer { wantsToPlayLock.unlock() }
            return storedWantsToPlay
        }
        set {
            wantsToPlayLock.lock()
            storedWantsToPlay = newValue
            wantsToPlayLock.unlock()
        }
    }
    private var equalizer = EqualizerSettings.flat
    private var limiterEnabled = true
    private var trackGainDB: Double = 0
    private struct PreparedNext {
        let track: ApoloTrack
        let token: FiniteReadCancellation
        let decoder: AudioDecoder
        let generation: UInt64
    }
    private var nextTrack: PreparedNext?
    private var nextTrackGeneration: UInt64 = 0
    private let preloadQueue = DispatchQueue(
        label: "com.apoloengine.decoder-preload",
        qos: .userInitiated
    )
    private let playbackStabilityConfiguration: PlaybackStabilityConfiguration
    private let decodeQueue = DispatchQueue(
        label: "com.apoloengine.decode",
        qos: .userInitiated
    )
    private var readInFlight = false
    private var readGeneration: UInt64 = 0
    private var pendingDedicatedRead: PendingDedicatedRead?
    private var timelineEnd: TimeInterval = 0
    /// Absolute synchronizer position where the current track starts. The
    /// public time is always relative to it, even after gapless switches.
    private var trackStart: TimeInterval = 0
    private let timelineLock = NSLock()
    private var finishToken: UInt64 = 0
    private struct PendingFinish {
        let token: UInt64
        let epoch: UInt64
        let finite: FiniteReadCancellation?
        let reason: String
    }
    private var pendingFinish: PendingFinish?
    private var finishPollToken: UInt64 = 0

    private enum DedicatedReadOutcome: @unchecked Sendable {
        case buffer(PCMBufferBox)
        case eof
        case failure(Error)
    }

    private struct PendingDedicatedRead {
        let outcome: DedicatedReadOutcome
        let readStarted: UInt64
        let beforeClock: TimeInterval
        let beforeAhead: TimeInterval
    }

    private var dedicatedDecodeEnabled: Bool {
        playbackStabilityConfiguration.dedicatedDecodeQueueEnabled
            && !isLive && recoveredOwner == nil && !recoveredSession
    }

    convenience init(
        onState: @escaping @Sendable (PlaybackState, UInt64) -> Void,
        onTime: @escaping @Sendable (TimeInterval, UInt64) -> Void,
        onTrackChange: @escaping @Sendable (ApoloTrack, UInt64) -> Void,
        diagnostics: AudioDiagnostics = AudioDiagnostics()
    ) {
        self.init(onState: { state, epoch, _ in onState(state, epoch) },
                  onTime: { time, epoch, _ in onTime(time, epoch) },
                  onTrackChange: { track, epoch, _ in onTrackChange(track, epoch) },
                  diagnostics: diagnostics)
    }

    init(
        onState: @escaping @Sendable (PlaybackState, UInt64, FinitePublicationStamp?) -> Void,
        onTime: @escaping @Sendable (TimeInterval, UInt64, FinitePublicationStamp?) -> Void,
        onTrackChange: @escaping @Sendable (ApoloTrack, UInt64, FinitePublicationStamp?) -> Void,
        diagnostics: AudioDiagnostics = AudioDiagnostics(),
        playbackStabilityConfiguration: PlaybackStabilityConfiguration = .inert,
        gaplessConfiguration: GaplessTransitionConfiguration = .inert,
        boundaryRecordSink: BoundaryRecordSink = InertBoundaryRecordSink()
    ) {
        self.audioOutput = gaplessConfiguration.pcmTransitionEnabled
            ? PCMHostAudioOutput(boundarySink: boundaryRecordSink)
            : AVSampleBufferHostOutput()
        self.onState = onState
        self.onTime = onTime
        self.onTrackChange = onTrackChange
        self.diagnostics = diagnostics
        self.playbackStabilityConfiguration = playbackStabilityConfiguration
        // Delay the initial rate change until AVFoundation has buffered enough
        // audio for a reliable start. Without this, the media clock can run
        // ahead of the very first PCM and make the intro sound clipped.
        // This applies to resumed/seeking playback too, without adding
        // synthetic silence or changing sample timestamps.
        audioOutput.delaysRateChangeUntilHasSufficientMediaData = true
        // Apple can automatically flush queued samples during rate changes.
        // Observe without changing playback yet; the iPhone A/B logs can show
        // whether a flush is correlated with the clipped initial transient.
        automaticFlushObserver = audioOutput.observeAutomaticFlushes { [weak self] seconds in
            let observed = self?.publicationSnapshot()
            self?.queue.async { [weak self] in
                guard let self else { return }
                let timestamp = seconds.map { String(format: "%.3f", $0) } ?? "unknown"
                self.diagnostics.emit(
                    "renderer.autoFlush epoch=\(self.currentPlaybackEpoch) "
                        + "flushAt=\(timestamp) "
                        + "started=\(self.started) wantsPlay=\(self.wantsToPlay)"
                )
                if let observed, observed.stamp?.isCurrent != false {
                    self.handleAutomaticFlush(observedEpoch: observed.epoch)
                }
                // The renderer discarded its queued PCM. Nothing may publish
                // `.playing` again until a fresh buffer is enqueued, even if
                // the stamp was stale and the re-prime path did not run.
                self.started = false
                self.diagnostics.emit(
                    "renderer.autoFlushPCMInvalidated epoch=\(self.currentPlaybackEpoch)"
                )
            }
        }
        timeObserver = audioOutput.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self, time.isNumeric else { return }
            let snapshot = self.publicationSnapshot()
            // A queued periodic tick may have been generated before a gapless
            // switch. For finite sources sample the current clock after the
            // identity snapshot, then reject if that identity retired.
            let seconds = snapshot.stamp == nil ? time.seconds : self.audioOutput.currentTime().seconds
            guard seconds.isFinite, snapshot.stamp?.isCurrent != false else { return }
            self.onTime(max(0, seconds - self.currentTrackStart), snapshot.epoch, snapshot.stamp)
        }
    }

    deinit {
        if let automaticFlushObserver {
            NotificationCenter.default.removeObserver(automaticFlushObserver)
        }
    }


    /// AVFoundation may discard the queued audio during a hardware route
    /// change while leaving the synchronizer's clock running. Serialized on
    /// the same queue as enqueues, rewind the decoder to the CURRENT clock,
    /// flush stranded buffers, and ask for fresh PCM. Do not restart at zero.
    private func handleAutomaticFlush(observedEpoch: UInt64) {
        if recoveredSession {
            guard observedEpoch == currentPlaybackEpoch, !recoveredFailed else { return }
            failRecoveredRefill("Recovered source requires reload after route flush")
            return
        }
        guard observedEpoch == currentPlaybackEpoch,
              finiteCancellation?.isCancelled != true,
              publicationSnapshot().stamp?.isCurrent != false,
              !isLive, decoder != nil, started else { return }

        let clock = audioOutput.currentTime().seconds
        guard RendererFlushPolicy.shouldReprime(
            clock: clock,
            timelineEnd: timelineEnd,
            didFinish: didFinish
        ) else {
            if nextTrack != nil {
                diagnostics.emit(
                    "renderer.autoFlushFinishDeferred epoch=\(currentPlaybackEpoch) "
                        + "reason=successorPending"
                )
            } else if RendererFlushPolicy.shouldFinishAtEnd(
                clock: clock,
                timelineEnd: timelineEnd,
                didFinish: didFinish
            ) {
                diagnostics.emit(
                    "renderer.autoFlushFinishScheduled epoch=\(currentPlaybackEpoch) "
                        + "clock=\(String(format: "%.3f", clock)) "
                        + "end=\(String(format: "%.3f", timelineEnd))"
                )
                finishFiniteAtEnd(reason: "autoFlush")
            } else {
                diagnostics.emit(
                    "renderer.autoFlush ignoredAtEnd epoch=\(currentPlaybackEpoch) "
                        + "clock=\(String(format: "%.3f", clock)) "
                        + "end=\(String(format: "%.3f", timelineEnd))"
                )
            }
            return
        }

        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let nowBuiltIn = outputs.isEmpty || outputs.allSatisfy {
            $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver
        }
        if RendererRouteRecoveryPolicy.requiresManualPlay(
            previouslyExternal: lastPCMRouteWasExternal,
            nowBuiltIn: nowBuiltIn
        ) {
            // Headphone removal must NOT silently start the phone speaker.
            // Stop the clock and retain the position for the user's next Play.
            audioOutput.setRate(0, time: audioOutput.currentTime())
            audioOutput.stopRequestingMediaData()
            requesting = false
            audioOutput.flush()
            started = false
            finishToken &+= 1
            awaitingManualRouteRecovery = true
            diagnostics.emit(
                "renderer.routeRecovery deferred=manualPlay output=builtIn "
                    + "epoch=\(currentPlaybackEpoch)"
            )
            return
        }
        _ = reprimeAtCurrentClock(reason: "automaticFlush")
    }

    @discardableResult
    private func reprimeAtCurrentClock(reason: String) -> Bool {
        let lifetime = finiteLifetime
        guard acceptsControl(lifetime: lifetime), !isLive, let decoder,
              let relative = RendererRouteRecoveryPolicy.recoveryPosition(
                  clock: audioOutput.currentTime().seconds,
                  trackStart: currentTrackStart
              ) else { return false }
        let absolute = currentTrackStart + relative
        audioOutput.setRate(0, time: audioOutput.currentTime())
        audioOutput.stopRequestingMediaData()
        requesting = false
        do {
            finiteCommittedOriginFrames = nil
            try decoder.seek(to: relative)
            guard acceptsControl(lifetime: lifetime) else { return false }
            // Apple recommends an explicit flush on the enqueue queue after
            // an automatic flush to discard any stranded future samples.
            audioOutput.flush()
            started = false
            timelineEnd = absolute
            finishToken &+= 1
            audioOutput.setRate(
                0, time: CMTime(seconds: absolute, preferredTimescale: 600)
            )
            awaitingManualRouteRecovery = false
            diagnostics.emit(
                "renderer.routeRecovery restart=\(String(format: "%.3f", relative)) "
                    + "reason=\(reason) wantsPlay=\(wantsToPlay) "
                    + "epoch=\(currentPlaybackEpoch)"
            )
            // First newly enqueued PCM will re-arm the existing preroll gate,
            // choosing rate 0 if Trop has paused in the meantime.
            startRequesting()
            return true
        } catch {
            guard acceptsControl(lifetime: lifetime) else { return false }
            awaitingManualRouteRecovery = false
            diagnostics.emit(
                "renderer.routeRecovery failed reason=\(reason) "
                    + "epoch=\(currentPlaybackEpoch)"
            )
            publish(.failed("Audio output recovery failed"))
            return false
        }
    }

    private var currentPlaybackEpoch: UInt64 {
        epochLock.lock()
        defer { epochLock.unlock() }
        return playbackEpoch
    }

    private func publicationSnapshot() -> (epoch: UInt64, stamp: FinitePublicationStamp?) {
        epochLock.lock()
        defer { epochLock.unlock() }
        return (playbackEpoch, publicationStamp)
    }

    private func setPublicationStamp(_ stamp: FinitePublicationStamp?) {
        epochLock.lock()
        publicationStamp = stamp
        epochLock.unlock()
    }

    private func submittedSnapshot() -> FiniteSuccessorLifetime? {
        submittedLock.lock()
        defer { submittedLock.unlock() }
        return submittedLifetime
    }

    private func installLifetime(_ lifetime: FiniteSuccessorLifetime?) {
        submittedLock.lock()
        let previous = submittedLifetime
        submittedLifetime = lifetime
        recoveredControlGeneration &+= 1
        submittedLock.unlock()
        previous?.invalidate()
    }

    // Called synchronously by the engine before probing a replacement.
    // A blocked successor is reachable even while the owner queue is busy.
    func invalidateFiniteSources() {
        let measured = submittedSnapshot() != nil
        let epoch = measured ? currentPlaybackEpoch : 0
        let begin = measured ? DispatchTime.now().uptimeNanoseconds : 0
        installLifetime(nil)
        if measured {
            let end = DispatchTime.now().uptimeNanoseconds
            diagnostics.emit("renderer.finiteInvalidation epoch=\(epoch) beginNs=\(begin) endNs=\(end)")
        }
    }

    // Isolated opt-in candidate, not called by existing engine Stop/Replace.
    // A return of true acknowledges this exact owner's reset. False means
    // no matching owner (never installed or already superseded); it must
    // not be interpreted as an acknowledgement for a newer source.
    @MainActor
    func retireFiniteSourceAndWait(
        additionalCancellation: FiniteReadCancellation? = nil
    ) async -> Bool {
        guard let retired = detachSubmittedLifetime() else {
            // A cold probe may have an engine token but no submitted host
            // lifetime. Do not wait for that token on MainActor either.
            await Task.detached(priority: .userInitiated) {
                additionalCancellation?.cancel()
            }.value
            return false
        }
        let epoch = currentPlaybackEpoch
        let (active, pending) = retired.takeRetiredTokens()
        diagnostics.emit("renderer.finiteAsyncRetirementStarted epoch=\(epoch)")
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.diagnostics.emit("renderer.finiteAsyncCancelStarted epoch=\(epoch)")
                // Preserve the exact token commit fence. Waiting is off the
                // main actor and not on the decoder/renderer owner queue.
                active?.cancel()
                pending?.cancel()
                if let additionalCancellation,
                   additionalCancellation !== active,
                   additionalCancellation !== pending {
                    additionalCancellation.cancel()
                }
                self.diagnostics.emit("renderer.finiteAsyncCancelReturned epoch=\(epoch)")
                self.queue.async {
                    guard self.finiteLifetime === retired else {
                        continuation.resume(returning: false)
                        return
                    }
                    self.reset()
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private func detachSubmittedLifetime() -> FiniteSuccessorLifetime? {
        submittedLock.lock()
        defer { submittedLock.unlock() }
        let previous = submittedLifetime
        submittedLifetime = nil
        recoveredControlGeneration &+= 1
        return previous
    }

    private func acceptsControl(lifetime: FiniteSuccessorLifetime?) -> Bool {
        finiteLifetime === lifetime && finiteCancellation?.isCancelled != true
            && publicationSnapshot().stamp?.isCurrent != false
    }

    private func setPlaybackEpoch(_ epoch: UInt64) {
        epochLock.lock()
        playbackEpoch = epoch
        epochLock.unlock()
    }

    var currentTime: TimeInterval {
        let seconds = audioOutput.currentTime().seconds
        guard seconds.isFinite else { return 0 }
        return max(0, seconds - currentTrackStart)
    }

    private var currentTrackStart: TimeInterval {
        timelineLock.lock()
        defer { timelineLock.unlock() }
        return trackStart
    }

    private func setTrackStart(_ value: TimeInterval) {
        timelineLock.lock()
        trackStart = value
        timelineLock.unlock()
    }

    var volume: Float {
        get { audioOutput.volume }
        set { audioOutput.volume = newValue }
    }

    func load(url: URL, httpHeaders: [String: String], epoch: UInt64 = 0,
              finiteCancellation: FiniteReadCancellation? = nil,
              sessionConfiguration: URLSessionConfiguration = .default,
              tracksCommittedPrefix: Bool = false,
              renewal: FiniteSourceRenewal? = nil,
              firstCommittedPrefix: (@Sendable (FiniteDecoderLease.CommittedPrefix) -> Void)? = nil) {
        let token = finiteCancellation ?? FiniteReadCancellation()
        let lifetime = FiniteSuccessorLifetime(initial: token)
        installLifetime(lifetime)
        queue.async { [weak self] in
            guard let self, lifetime.isCurrent(token) else { return }
            self.reset()
            self.setPlaybackEpoch(epoch)
            self.finiteCancellation = token
            self.finiteLifetime = lifetime
            self.finiteConfiguration = sessionConfiguration
            self.setPublicationStamp(FinitePublicationStamp(lifetime: lifetime, token: token))
            do {
                let decoder = AudioDecoder()
                decoder.processingSettings = self.equalizer
                decoder.limiterEnabled = self.limiterEnabled
                decoder.trackGainDB = self.trackGainDB
                try decoder.open(
                    url: url, httpHeaders: httpHeaders, diagnostics: self.diagnostics,
                    finiteCancellation: token,
                    sessionConfiguration: sessionConfiguration
                )
                guard lifetime.isCurrent(token) else {
                    decoder.close()
                    return
                }
                self.decoder = decoder
                self.finiteCommittedOriginFrames = 0
                if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    self.tracksCommittedPrefix = tracksCommittedPrefix || renewal != nil
                    self.finiteSourceRenewal = renewal
                    self.firstCommittedPrefixObserver = firstCommittedPrefix
                }
                self.wantsToPlay = true
                self.publish(.loading)
                self.startRequesting()
            } catch {
                guard self.finiteCancellation?.isCancelled != true else { return }
                self.publish(.failed(Self.describe(error)))
            }
        }
    }

    /// Adopts a source the engine already opened and probed.
    func load(
        source: OpenedSource,
        isLive: Bool = false,
        epoch: UInt64 = 0,
        finiteCancellation: FiniteReadCancellation? = nil,
        sessionConfiguration: URLSessionConfiguration = .default,
        tracksCommittedPrefix: Bool = false,
        renewal: FiniteSourceRenewal? = nil
    ) {
        let token = isLive ? nil : (finiteCancellation ?? FiniteReadCancellation())
        let lifetime = token.map { FiniteSuccessorLifetime(initial: $0) }
        installLifetime(lifetime)
        queue.async { [weak self] in
            guard let self else { return }
            if let lifetime, let token, !lifetime.isCurrent(token) {
                source.close()
                return
            }
            self.reset()
            self.setPlaybackEpoch(epoch)
            self.isLive = isLive
            self.finiteCancellation = token
            self.finiteLifetime = lifetime
            self.finiteConfiguration = sessionConfiguration
            if let lifetime, let token {
                self.setPublicationStamp(FinitePublicationStamp(lifetime: lifetime, token: token))
            }
            do {
                let decoder = AudioDecoder()
                decoder.processingSettings = self.equalizer
                decoder.limiterEnabled = self.limiterEnabled
                decoder.trackGainDB = self.trackGainDB
                try decoder.adopt(source)
                guard self.finiteCancellation?.isCancelled != true else {
                    decoder.close()
                    return
                }
                self.decoder = decoder
                if (tracksCommittedPrefix || renewal != nil), finiteCancellation != nil, !isLive {
                    self.finiteCommittedOriginFrames = 0
                    self.tracksCommittedPrefix = true
                    self.finiteSourceRenewal = renewal
                }
                self.wantsToPlay = true
                self.publish(.loading)
                self.startRequesting()
            } catch {
                guard self.finiteCancellation?.isCancelled != true else { return }
                self.publish(.failed(Self.describe(error)))
            }
        }
    }

    func play() {
        let lifetime = submittedSnapshot()
        queue.async { [weak self] in
            guard let self, self.acceptsControl(lifetime: lifetime) else { return }
            guard !self.recoveredFailed else { return }
            self.wantsToPlay = true
            if self.awaitingManualRouteRecovery {
                guard self.reprimeAtCurrentClock(reason: "manualPlay") else {
                    return
                }
            } else if self.started {
                self.audioOutput.setRate(1, time: self.audioOutput.currentTime())
            }
            if PlaybackLivenessPolicy.shouldPublishPlaying(
                hasPCM: self.started,
                wantsPlay: self.wantsToPlay,
                started: self.started
            ) {
                self.publish(.playing)
            }
            self.startRequesting()
            self.resumeFinishPollIfNeeded()
        }
    }

    func pause() {
        let lifetime = submittedSnapshot()
        // Control must not wait behind a blocking decoder/HTTP read on `queue`.
        // Stop the acoustic clock immediately; the serial queue still owns the
        // authoritative state transition once it is free.
        wantsToPlay = false
        audioOutput.setRate(0, time: audioOutput.currentTime())
        publish(.paused)
        diagnostics.emit(
            "renderer.controlPause immediate=true epoch=\(currentPlaybackEpoch)"
        )
        queue.async { [weak self] in
            guard let self, self.acceptsControl(lifetime: lifetime) else { return }
            guard !self.recoveredFailed else { return }
            self.wantsToPlay = false
            if self.started {
                self.audioOutput.setRate(0, time: self.audioOutput.currentTime())
            }
            self.publish(.paused)
        }
    }

    func seek(to seconds: TimeInterval) {
        let lifetime = advanceRecoveredControlGeneration()
        let observed = publicationSnapshot().stamp
        // Do not keep playing the pre-seek audio while the serial queue is
        // blocked in I/O; the queued seek still performs the real flush/seek.
        audioOutput.setRate(0, time: audioOutput.currentTime())
        diagnostics.emit(
            "renderer.controlSeek immediate=true epoch=\(currentPlaybackEpoch)"
        )
        // During initial load there may not yet be a published stamp. The
        // submitted lifetime still identifies that queued source. Once a
        // stamp exists, a relative seek belongs to that exact track.
        let stamp = observed?.lifetime === lifetime ? observed : nil
        queue.async { [weak self] in
            guard let self, self.acceptsControl(lifetime: lifetime),
                  stamp?.isCurrent != false else { return }
            if self.recoveredSession {
                self.failRecoveredRefill("Recovered source requires reload for seek")
                return
            }
            guard let decoder = self.decoder else { return }
            self.cancelDedicatedReadIfNeeded()
            do {
                let relativeTarget = max(0, seconds)
                let target = self.currentTrackStart + relativeTarget
                self.finiteCommittedOriginFrames = nil
                try decoder.seek(to: relativeTarget)
                guard self.acceptsControl(lifetime: lifetime), stamp?.isCurrent != false else { return }
                self.awaitingManualRouteRecovery = false
                // Never run the synchronizer across an empty flushed renderer:
                // the old code resumed rate=1 here, before the first new PCM.
                // First PCM now re-arms playback with the preroll gate.
                self.audioOutput.setRate(0, time: self.audioOutput.currentTime())
                self.audioOutput.flush()
                self.started = false
                self.timelineEnd = target
                self.finishToken &+= 1
                self.audioOutput.setRate(
                    0,
                    time: CMTime(seconds: target, preferredTimescale: 600)
                )
                self.diagnostics.emit(
                    "renderer.seek epoch=\(self.currentPlaybackEpoch) "
                        + "target=\(String(format: "%.3f", relativeTarget)) "
                        + "wantsPlay=\(self.wantsToPlay) awaitingFirstPCM=true"
                )
                // Prepare the first sample even if the user seeks while
                // paused; setRate(0) keeps it silent until Play.
                self.startRequesting()
            } catch {
                guard self.acceptsControl(lifetime: lifetime), stamp?.isCurrent != false else { return }
                self.publish(.failed("Seek failed"))
            }
        }
    }

    func stop() {
        invalidateFiniteSources()
        queue.async { [weak self] in
            guard let self else { return }
            self.reset()
            self.publish(.idle)
        }
    }

    func configure(
        equalizer: EqualizerSettings,
        limiterEnabled: Bool,
        trackGainDB: Double
    ) {
        _ = advanceRecoveredControlGeneration()
        queue.async { [weak self] in
            guard let self else { return }
            if self.recoveredSession {
                self.failRecoveredRefill("Recovered source requires reload for processing changes")
            }
            self.finiteCommittedOriginFrames = nil
            self.equalizer = equalizer
            self.limiterEnabled = limiterEnabled
            self.trackGainDB = trackGainDB
            self.cancelDedicatedReadIfNeeded()
            self.decoder?.updateProcessing(
                settings: equalizer,
                limiterEnabled: limiterEnabled,
                trackGainDB: trackGainDB
            )
        }
    }

    private func startRequesting() {
        guard !requesting, !recoveredReplacementPending, decoder != nil || recoveredOwner != nil,
              finiteCancellation?.isCancelled != true else { return }
        requesting = true
        audioOutput.requestMediaDataWhenReady(on: queue) { [weak self] in
            self?.provideMoreMedia()
        }
    }

    // Cancellation is not EOF or a decoder failure. These cooperative checks
    // are complemented by the final finite PCM commit fence below.
    private func stopCancelledFiniteRead() -> Bool {
        guard finiteCancellation?.isCancelled == true else { return false }
        requesting = false
        audioOutput.stopRequestingMediaData()
        if recoveredSession {
            audioOutput.setRate(0, time: audioOutput.currentTime())
            audioOutput.flush()
            finishToken &+= 1
            wantsToPlay = false
            recoveredFailed = true
            retireRecoveredOwner()
        }
        return true
    }

    private func provideMoreMedia() {
        // One buffer per callback. The renderer calls this again as soon as
        // it wants more, so control commands queued on this serial queue
        // (pause, seek, load) run between refill steps instead of waiting for
        // a long burst to finish.
        guard !stopCancelledFiniteRead(), !recoveredReplacementPending,
              audioOutput.isReadyForMoreMediaData else { return }
        guard decoder != nil || recoveredOwner != nil else {
            requesting = false
            return
        }

        if dedicatedDecodeEnabled, pendingDedicatedRead == nil {
            guard !readInFlight else { return }
            startDedicatedRead()
            return
        }

        var readStarted = DispatchTime.now().uptimeNanoseconds
        var beforeClock = audioOutput.currentTime().seconds
        var beforeAhead = max(0, timelineEnd - beforeClock)
        let buffer: CMSampleBuffer?
        if let pending = pendingDedicatedRead {
            pendingDedicatedRead = nil
            readStarted = pending.readStarted
            beforeClock = pending.beforeClock
            beforeAhead = pending.beforeAhead
            switch pending.outcome {
            case .buffer(let box):
                buffer = box.buffer
            case .eof:
                buffer = nil
            case .failure(let error):
                handleDecodeFailure(
                    error,
                    readStarted: readStarted,
                    beforeClock: beforeClock,
                    beforeAhead: beforeAhead
                )
                return
            }
        } else {
            do {
                if let owner = recoveredOwner {
                    let snapshot = publicationSnapshot()
                    guard let stamp = snapshot.stamp else { throw CancellationError() }
                    buffer = try owner.read(stamp: stamp, epoch: snapshot.epoch)
                } else {
                    buffer = try decoder?.readNextBuffer()
                }
            } catch {
                handleDecodeFailure(
                    error,
                    readStarted: readStarted,
                    beforeClock: beforeClock,
                    beforeAhead: beforeAhead
                )
                return
            }
        }

        if stopCancelledFiniteRead() { return }
        let readMs = AudioDiagnostics.elapsedMs(since: readStarted)
        if readMs >= 120, !isLive {
            let afterClock = audioOutput.currentTime().seconds
            diagnostics.emit(
                "renderer.slowDecode epoch=\(currentPlaybackEpoch) ms=\(readMs) "
                    + "aheadBefore=\(String(format: "%.3f", beforeAhead)) "
                    + "aheadAfter=\(String(format: "%.3f", max(0, timelineEnd - afterClock))) "
                    + "sample=\(buffer == nil ? "eof" : "pcm")"
            )
        }
        if let buffer {
            if recoveredOwner != nil {
                if !enqueueRecoveredRefill(buffer) {
                    failRecoveredRefill("Recovered PCM publication rejected")
                } else if let plan = recoveredReplacementPlan {
                    recoveredReplacementPlan = nil
                    beginRecoveredReplacement(plan)
                }
            } else {
                enqueueDecoded(buffer)
            }
            return
        }
        if recoveredOwner != nil { retireRecoveredOwner() }

        if isLive {
            // Indefinite stations must not complete the track or auto-advance
            // a song queue when a decoder reports EOF.
            requesting = false
            audioOutput.stopRequestingMediaData()
            audioOutput.setRate(0, time: audioOutput.currentTime())
            publish(.failed("Live stream ended"))
            return
        }

        if stopCancelledFiniteRead() { return }
        if let next = nextTrack {
            if start(next: next.track, reservation: next.token) {
                return
            }
        }

        if stopCancelledFiniteRead() { return }
        diagnostics.emit(
            "renderer.decoderEOF epoch=\(currentPlaybackEpoch) "
                + "clock=\(String(format: "%.3f", audioOutput.currentTime().seconds)) "
                + "timelineEnd=\(String(format: "%.3f", timelineEnd)) "
                + "remaining=\(String(format: "%.3f", max(0, timelineEnd - audioOutput.currentTime().seconds))) "
                + "wantsPlay=\(wantsToPlay)"
        )
        finishFiniteAtEnd(reason: "decoderEOF")
    }

    private func startDedicatedRead() {
        guard let decoder else {
            requesting = false
            return
        }
        readInFlight = true
        let generation = readGeneration
        let readStarted = DispatchTime.now().uptimeNanoseconds
        let beforeClock = audioOutput.currentTime().seconds
        let beforeAhead = max(0, timelineEnd - beforeClock)
        decodeQueue.async { [weak self] in
            let outcome: DedicatedReadOutcome
            do {
                if let buffer = try decoder.readNextBuffer() {
                    outcome = .buffer(PCMBufferBox(buffer))
                } else {
                    outcome = .eof
                }
            } catch {
                outcome = .failure(error)
            }
            self?.queue.async { [weak self] in
                guard let self, self.readGeneration == generation else { return }
                self.readInFlight = false
                self.pendingDedicatedRead = PendingDedicatedRead(
                    outcome: outcome,
                    readStarted: readStarted,
                    beforeClock: beforeClock,
                    beforeAhead: beforeAhead
                )
                if self.audioOutput.isReadyForMoreMediaData {
                    self.provideMoreMedia()
                }
            }
        }
    }

    private func handleDecodeFailure(
        _ error: Error,
        readStarted: UInt64,
        beforeClock: TimeInterval,
        beforeAhead: TimeInterval
    ) {
        if stopCancelledFiniteRead() { return }
        if recoveredSession {
            failRecoveredRefill(Self.describe(error))
            return
        }
        if let fault = error as? ApoloError {
            switch fault {
            case .readFailed, .decodeFailed:
                // A truncated/refused range can surface as a decoder error
                // before av_read_frame reports the transport failure. Both
                // are source-read failures for finite renewal eligibility.
                failedOriginRead = committedOriginProof != nil
            default:
                break
            }
        }
        diagnostics.emit(
            "renderer.decodeFailure epoch=\(currentPlaybackEpoch) "
                + "readMs=\(AudioDiagnostics.elapsedMs(since: readStarted)) "
                + "clock=\(String(format: "%.3f", beforeClock)) "
                + "ahead=\(String(format: "%.3f", beforeAhead))"
        )
        requesting = false
        audioOutput.stopRequestingMediaData()
        audioOutput.setRate(0, time: audioOutput.currentTime())
        let reason = Self.describe(error)
        if !beginFiniteSourceRenewal(failure: reason) {
            publish(.failed(reason))
        }
    }

    /// Reset path: detach the decoder that owns an in-flight dedicated read
    /// and let decodeQueue close it once the canceled read returns. Host reset
    /// must never block on decodeQueue.sync while a caller is replacing a
    /// source.
    private func detachDedicatedReadForReset() -> AudioDecoder? {
        guard playbackStabilityConfiguration.dedicatedDecodeQueueEnabled else { return nil }
        readGeneration &+= 1
        pendingDedicatedRead = nil
        guard readInFlight, let decoder else { return nil }
        decoder.cancelPendingRead()
        readInFlight = false
        return decoder
    }

    /// Called on the host queue before any control/decoder operation. It wakes
    /// and drains a dedicated read so the decoder can be touched exclusively
    /// by the host queue for seek/close/update.
    private func cancelDedicatedReadIfNeeded() {
        guard playbackStabilityConfiguration.dedicatedDecodeQueueEnabled else { return }
        readGeneration &+= 1
        pendingDedicatedRead = nil
        guard readInFlight else { return }
        decoder?.cancelPendingRead()
        decodeQueue.sync {}
        readInFlight = false
    }

    /// Publishes `.finished` only after the renderer clock actually reaches the
    /// queued tail. A paused clock suspends the poll; resuming re-arms it.
    private func finishFiniteAtEnd(reason: String) {
        requesting = false
        audioOutput.stopRequestingMediaData()
        (audioOutput as? PCMHostAudioOutput)?.finishOutgoing()
        finishToken &+= 1
        let token = finishToken
        let finiteAtEOF = finiteCancellation
        let epochAtEOF = currentPlaybackEpoch
        pendingFinish = PendingFinish(
            token: token,
            epoch: epochAtEOF,
            finite: finiteAtEOF,
            reason: reason
        )
        finishPollToken = 0
        diagnostics.emit(
            "renderer.finishScheduled epoch=\(currentPlaybackEpoch) "
                + "clock=\(String(format: "%.3f", audioOutput.currentTime().seconds)) "
                + "timelineEnd=\(String(format: "%.3f", timelineEnd)) "
                + "token=\(token) reason=\(reason) clockAware=true"
        )
        scheduleFinishPoll()
    }

    private func scheduleFinishPoll() {
        guard let pending = pendingFinish,
              pending.token == finishToken else { return }
        let token = pending.token
        if finishPollToken == token { return }
        let epoch = pending.epoch
        let finite = pending.finite
        finishPollToken = token
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            if self.finishPollToken == token { self.finishPollToken = 0 }
            guard self.finishToken == token,
                  self.currentPlaybackEpoch == epoch,
                  self.finiteCancellation === finite,
                  finite?.isCancelled != true,
                  !self.didFinish else { return }
            guard let pending = self.pendingFinish, pending.token == token else { return }
            if !self.wantsToPlay || self.audioOutput.rate == 0 {
                self.diagnostics.emit(
                    "renderer.finishPollSuspended epoch=\(epoch) "
                        + "clock=\(String(format: "%.3f", self.audioOutput.currentTime().seconds)) "
                        + "timelineEnd=\(String(format: "%.3f", self.timelineEnd))"
                )
                return
            }
            let clock = self.audioOutput.currentTime().seconds
            if self.timelineEnd <= 0 || clock >= self.timelineEnd - 0.02 {
                self.fireFinish(pending, clock: clock)
            } else {
                self.scheduleFinishPoll()
            }
        }
    }

    private func resumeFinishPollIfNeeded() {
        guard pendingFinish != nil, !didFinish else { return }
        scheduleFinishPoll()
    }

    private func fireFinish(_ pending: PendingFinish, clock: TimeInterval) {
        guard pending.token == finishToken,
              pending.epoch == currentPlaybackEpoch,
              finiteCancellation === pending.finite,
              pending.finite?.isCancelled != true else { return }
        diagnostics.emit(
            "renderer.finishFired epoch=\(currentPlaybackEpoch) "
                + "clock=\(String(format: "%.3f", audioOutput.currentTime().seconds)) "
                + "timelineEnd=\(String(format: "%.3f", timelineEnd)) "
                + "ahead=\(String(format: "%.3f", max(0, timelineEnd - audioOutput.currentTime().seconds))) "
                + "wantsPlay=\(wantsToPlay) reason=\(pending.reason)"
        )
        if let finite = pending.finite {
            let time = audioOutput.currentTime()
            guard finite.beginActive() else { return }
            audioOutput.setRate(0, time: time)
            finite.endActive()
        } else {
            audioOutput.setRate(0, time: audioOutput.currentTime())
        }
        pendingFinish = nil
        finishPollToken = 0
        didFinish = true
        publish(.finished)
    }

    private func enqueueDecoded(_ buffer: CMSampleBuffer) {
        if let finite = finiteCancellation {
            enqueueFiniteDecoded(buffer, token: finite)
            return
        }
        if !started {
            started = true
            // Snapshot only when a new renderer timeline starts; avoid
            // querying AVAudioSession on every high-frequency PCM refill.
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            lastPCMRouteWasExternal = !outputs.isEmpty && outputs.contains {
                $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
            }
            let start = CMSampleBufferGetPresentationTimeStamp(buffer)
            if !isLive {
                diagnostics.emit(
                    "renderer.firstPCM epoch=\(currentPlaybackEpoch) "
                        + "pts=\(String(format: "%.3f", start.seconds)) "
                        + "clockBefore=\(String(format: "%.3f", audioOutput.currentTime().seconds)) "
                        + "wantsPlay=\(wantsToPlay) "
                        + "prerollGate=\(audioOutput.delaysRateChangeUntilHasSufficientMediaData)"
                )
            }
            audioOutput.setRate(wantsToPlay ? 1 : 0, time: start)
            if PlaybackLivenessPolicy.shouldPublishPlaying(
                hasPCM: true,
                wantsPlay: wantsToPlay,
                started: true
            ) {
                publish(.playing)
            }
        }
        timelineEnd = max(timelineEnd, Self.endSeconds(of: buffer))
        audioOutput.enqueue(buffer)
    }

    // The source token is the identity owned by this serial decoder queue.
    // Cancel and PCM commit linearize on the same lock. Prepare everything
    // outside it; only the synchronous renderer/timeline commit is inside.
    // No network, decoder close, diagnostics or client callback under lock.
    private func enqueueFiniteDecoded(_ buffer: CMSampleBuffer, token: FiniteReadCancellation) {
        let first = !started
        let successorFirst = awaitingSuccessorPCM
        let epoch = currentPlaybackEpoch
        let end = Self.endSeconds(of: buffer)
        let start = CMSampleBufferGetPresentationTimeStamp(buffer)
        var external = false
        var firstEvent: String?
        if first {
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            external = !outputs.isEmpty && outputs.contains {
                $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
            }
            firstEvent = "renderer.firstPCM epoch=\(epoch) "
                + "pts=\(String(format: "%.3f", start.seconds)) "
                + "clockBefore=\(String(format: "%.3f", audioOutput.currentTime().seconds)) "
                + "wantsPlay=\(wantsToPlay) "
                + "prerollGate=\(audioOutput.delaysRateChangeUntilHasSufficientMediaData)"
            // A diagnostic observer may request cancellation here. The gate
            // below, rather than the earlier cooperative check, decides.
            diagnostics.emit("renderer.finitePCMPrepared epoch=\(epoch)")
        }
        let measured = first || successorFirst
        let beforeCommit = measured ? DispatchTime.now().uptimeNanoseconds : 0
        guard finiteCancellation === token, token.beginActive() else {
            diagnostics.emit("renderer.finitePCMRejected epoch=\(epoch)")
            _ = stopCancelledFiniteRead()
            return
        }
        let acquired = measured ? DispatchTime.now().uptimeNanoseconds : 0
        var rateNs: UInt64 = 0
        if first {
            started = true
            lastPCMRouteWasExternal = external
        }
        timelineEnd = max(timelineEnd, end)
        let beforeEnqueue = measured ? DispatchTime.now().uptimeNanoseconds : 0
        audioOutput.enqueue(buffer)
        let afterEnqueue = measured ? DispatchTime.now().uptimeNanoseconds : 0
        if first {
            let beforeRate = DispatchTime.now().uptimeNanoseconds
            audioOutput.setRate(wantsToPlay ? 1 : 0, time: start)
            rateNs = DispatchTime.now().uptimeNanoseconds - beforeRate
        }
        if let frames = finiteCommittedOriginFrames {
            let (sum, overflow) = frames.addingReportingOverflow(Int64(CMSampleBufferGetNumSamples(buffer)))
            finiteCommittedOriginFrames = overflow ? nil : sum
        }
        awaitingSuccessorPCM = false
        let committed = measured ? DispatchTime.now().uptimeNanoseconds : 0
        token.endActive()
        if first, finiteCancellation === token, !token.isCancelled,
           PlaybackLivenessPolicy.shouldPublishPlaying(
               hasPCM: true, wantsPlay: wantsToPlay, started: started
           ) {
            publish(.playing)
        }
        if measured {
            let released = DispatchTime.now().uptimeNanoseconds
            diagnostics.emit("renderer.finiteCommitWindow epoch=\(epoch) acquiredNs=\(acquired) committedNs=\(committed) releasedNs=\(released)")
            diagnostics.emit("renderer.finiteCommitTiming epoch=\(epoch) waitNs=\(acquired - beforeCommit) holdNs=\(committed - acquired)"
                + " rateNs=\(rateNs) enqueueNs=\(afterEnqueue - beforeEnqueue)"
                + " first=\(first ? 1 : 0) successor=\(successorFirst ? 1 : 0)")
        }
        if tracksCommittedPrefix {
            appendCommittedOriginPCM(buffer, token: token)
        }
        // Take the first committed prefix outside the cancellation lock.
        if let observe = firstCommittedPrefixObserver {
            firstCommittedPrefixObserver = nil
            let snapshot = publicationSnapshot()
            if let stamp = snapshot.stamp, stamp.token === token, stamp.isCurrent,
               let frames = finiteCommittedOriginFrames,
               frames == Int64(CMSampleBufferGetNumSamples(buffer)),
               let description = CMSampleBufferGetFormatDescription(buffer),
               let format = CMAudioFormatDescriptionGetStreamBasicDescription(description),
               let rate = Int32(exactly: format.pointee.mSampleRate) {
                var proof = FiniteDecoderLease.OriginProof(rate: rate)
                if proof.append(buffer), stamp.isCurrent {
                    observe(.init(stamp: stamp, epoch: snapshot.epoch, frames: frames,
                                  rate: rate, digest: proof.digest()))
                }
            }
        }
        // Synchronous observation of the actual submitted buffer, only
        // after releasing the cancellation lock. No acoustic claim.
        finiteCommitObserver?(buffer, epoch)
        if let firstEvent {
            diagnostics.emit(firstEvent)
            if let description = CMSampleBufferGetFormatDescription(buffer),
               let audio = CMAudioFormatDescriptionGetStreamBasicDescription(description) {
                let format = audio.pointee.mFormatID
                let output = format == kAudioFormatEnhancedAC3 ? "eac3" : format == kAudioFormatLinearPCM ? "pcm" : "other"
                diagnostics.emit("renderer.output epoch=\(epoch) format=\(output)")
            }
        }
        if successorFirst { diagnostics.emit("renderer.finiteSuccessorFirstPCM epoch=\(epoch)") }
    }

    // Explicit experimental renderer acceptance path, not called by ApoloEngine.
    // Install a dedicated finite lifetime, prepare off the renderer queue,
    // then consume only buffers read from its transferred owner. The host
    // remains paused; this validates real enqueue, not acoustic output.
    @MainActor
    func submitRecoveredPCMForAcceptance(
        verified: FiniteSourceIdentity.IdentityObservation,
        rate: Int32, boundary: Int64, epoch: UInt64,
        cancellation token: FiniteReadCancellation
    ) async -> Int {
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        let availability = FiniteDecoderLease.FormatAvailability()
        let producer = FiniteDecoderLease.Producer(availability: availability)
        let ready: Bool = await withCheckedContinuation { continuation in
            if !availability.start(completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: false)
            }
        }
        guard ready, !token.isCancelled else { return 0 }
        installLifetime(lifetime)
        let deadline = DispatchTime.now() + 2
        let prepared: Result<FiniteDecoderLease, Error>? = await withCheckedContinuation { continuation in
            if !producer.submit(verified: verified, stamp: stamp, epoch: epoch, boundary: boundary,
                                rate: rate, deadline: deadline,
                                completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: nil)
            }
        }
        guard case let .success(lease)? = prepared else { return 0 }
        return await withCheckedContinuation { continuation in
            queue.async {
                defer { availability.retire(); try? lease.abandon() }
                guard self.submittedSnapshot() === lifetime, stamp.isCurrent else {
                    continuation.resume(returning: 0)
                    return
                }
                self.reset()
                self.setPlaybackEpoch(epoch)
                self.finiteLifetime = lifetime
                self.finiteCancellation = token
                self.setPublicationStamp(stamp)
                guard let owner = try? lease.take(stamp: stamp, epoch: epoch, boundary: boundary,
                                                  rate: rate, deadline: deadline) else {
                    continuation.resume(returning: 0)
                    return
                }
                let fence = FiniteDecoderLease.PublicationFence(stamp: stamp, epoch: epoch,
                                                                rate: rate, boundary: boundary)
                var committed = 0
                // Bounded acceptance only: at most two buffers. Do not
                // introduce a refill loop or interfere with normal playback.
                for _ in 0..<2 {
                    guard self.audioOutput.isReadyForMoreMediaData,
                          let pcm = try? owner.read(stamp: stamp, epoch: epoch) else { break }
                    self.diagnostics.emit("renderer.recoveredPCMPrepared epoch=\(epoch) index=\(committed)")
                    let snapshot = self.publicationSnapshot()
                    guard snapshot.epoch == epoch, let current = snapshot.stamp,
                          self.finiteLifetime === lifetime, self.finiteCancellation === token,
                          self.submittedSnapshot() === lifetime else { break }
                    let end = Self.endSeconds(of: pcm)
                    guard fence.commit(pcm, stamp: current, epoch: snapshot.epoch, submit: { buffer in
                        self.audioOutput.enqueue(buffer)
                        self.timelineEnd = max(self.timelineEnd, end)
                    }) else { break }
                    committed += 1
                    self.finiteCommitObserver?(pcm, epoch)
                }
                fence.retire()
                do { try owner.close() }
                catch { self.diagnostics.emit("renderer.recoveredCleanupFailed epoch=\(epoch)") }
                // Return only after resource close. Renderer remains paused.
                continuation.resume(returning: committed)
            }
        }
    }

    // Experimental midstream transaction on a dedicated acceptance host.
    // Starts from the same verified bytes, publishes a real original prefix,
    // keeps that owner until the first replacement PCM is committed, then
    // continues with the replacement. No reset/flush at the handoff.
    // The regular refill loop is deliberately not involved yet.
    @MainActor
    func submitMidstreamRecoveryForAcceptance(
        verified: FiniteSourceIdentity.IdentityObservation,
        rate: Int32, epoch: UInt64, cancellation token: FiniteReadCancellation,
        rejectReplacement: Bool = false
    ) async -> (original: Int, replacement: Int, rolledBack: Bool, cleanup: Bool) {
        let empty = (original: 0, replacement: 0, rolledBack: false, cleanup: true)
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        // Acceptance must never replace an already submitted lifetime.
        guard submittedSnapshot() == nil, !token.isCancelled else { return empty }
        let formats = FiniteDecoderLease.FormatAvailability()
        let ready: Bool = await withCheckedContinuation { continuation in
            if !formats.start(completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: false)
            }
        }
        guard ready, !token.isCancelled else { return empty }
        defer { formats.retire() }
        // Atomic conditional install: a competing load wins, not this experiment.
        guard installAcceptanceLifetimeIfEmpty(lifetime) else { return empty }
        let originalProducer = FiniteDecoderLease.Producer(availability: formats)
        let replacementProducer = FiniteDecoderLease.Producer(availability: formats)
        func prepare(_ producer: FiniteDecoderLease.Producer, _ boundary: Int64,
                     _ deadline: DispatchTime) async -> FiniteDecoderLease? {
            await withCheckedContinuation { continuation in
                if !producer.submit(verified: verified, stamp: stamp, epoch: epoch,
                                    boundary: boundary, rate: rate, deadline: deadline,
                                    completion: { continuation.resume(returning: try? $0.get()) }) {
                    continuation.resume(returning: nil)
                }
            }
        }
        let firstDeadline = DispatchTime.now() + 2
        guard let initial = await prepare(originalProducer, 0, firstDeadline) else {
            retireAcceptanceLifetime(lifetime)
            return empty
        }
        // Establish real original owner and publish exactly one original buffer.
        let original: FiniteDecoderLease.Owner? = await withCheckedContinuation { continuation in
            queue.async {
                guard self.submittedSnapshot() === lifetime, stamp.isCurrent,
                      let owner = try? initial.take(stamp: stamp, epoch: epoch, boundary: 0,
                                                    rate: rate, deadline: firstDeadline) else {
                    try? initial.abandon()
                    continuation.resume(returning: nil)
                    return
                }
                self.reset()
                self.setPlaybackEpoch(epoch)
                self.finiteLifetime = lifetime
                self.finiteCancellation = token
                self.setPublicationStamp(stamp)
                let fence = FiniteDecoderLease.PublicationFence(stamp: stamp, epoch: epoch, rate: rate, boundary: 0)
                guard self.audioOutput.isReadyForMoreMediaData,
                      let pcm = try? owner.read(stamp: stamp, epoch: epoch),
                      CMSampleBufferGetNumSamples(pcm) == 4096,
                      fence.commit(pcm, stamp: stamp, epoch: epoch, submit: { buffer in
                          self.audioOutput.enqueue(buffer)
                          self.timelineEnd = Self.endSeconds(of: buffer)
                      }) else {
                    try? owner.close()
                    continuation.resume(returning: nil)
                    return
                }
                self.finiteCommitObserver?(pcm, epoch)
                continuation.resume(returning: owner)
            }
        }
        guard let original else {
            retireAcceptanceLifetime(lifetime)
            return empty
        }
        // Keep original alive across async preparation. Exact 4096-frame
        // boundary is derived from the committed prefix in this fixture.
        let deadline = DispatchTime.now() + 2
        let candidate = await prepare(replacementProducer, rejectReplacement ? 4097 : 4096, deadline)
        let result: (original: Int, replacement: Int, rolledBack: Bool, cleanup: Bool) =
            await withCheckedContinuation { continuation in
            queue.async {
                var originalFrames = 4096
                var replacementFrames = 0
                var rolledBack = false
                var cleanup = true
                var adopted: FiniteDecoderLease.Owner?
                let snapshot = self.publicationSnapshot()
                let fence = FiniteDecoderLease.PublicationFence(stamp: stamp, epoch: epoch,
                                                                rate: rate, boundary: 4096)
                func isCurrentBoundary() -> Bool {
                    self.submittedSnapshot() === lifetime && self.finiteLifetime === lifetime
                        && self.finiteCancellation === token && stamp.isCurrent
                        && self.publicationSnapshot().epoch == epoch
                        && self.timelineEnd == Double(4096) / Double(rate)
                }
                func publish(_ pcm: CMSampleBuffer) -> Bool {
                    let current = self.publicationSnapshot()
                    guard self.submittedSnapshot() === lifetime, self.finiteLifetime === lifetime,
                          self.finiteCancellation === token, current.epoch == epoch,
                          let currentStamp = current.stamp, self.audioOutput.isReadyForMoreMediaData else { return false }
                    let end = Self.endSeconds(of: pcm)
                    guard fence.commit(pcm, stamp: currentStamp, epoch: current.epoch, submit: { buffer in
                        self.audioOutput.enqueue(buffer)
                        self.timelineEnd = end
                    }) else { return false }
                    self.finiteCommitObserver?(pcm, epoch)
                    return true
                }
                if snapshot.epoch == epoch, isCurrentBoundary() {
                    if let candidate,
                       let owner = try? candidate.take(stamp: stamp, epoch: epoch, boundary: 4096,
                                                       rate: rate, deadline: deadline) {
                        adopted = owner
                        if let pcm = try? owner.read(stamp: stamp, epoch: epoch), publish(pcm) {
                            replacementFrames += CMSampleBufferGetNumSamples(pcm)
                        }
                    }
                    if replacementFrames > 0, let adopted {
                        // Only after actual first replacement enqueue.
                        do { try original.close() } catch { cleanup = false }
                        for _ in 0..<2 {
                            guard let pcm = try? adopted.read(stamp: stamp, epoch: epoch),
                                  publish(pcm) else { break }
                            replacementFrames += CMSampleBufferGetNumSamples(pcm)
                        }
                    } else if isCurrentBoundary() {
                        rolledBack = true
                        for _ in 0..<3 {
                            guard let pcm = try? original.read(stamp: stamp, epoch: epoch),
                                  publish(pcm) else { break }
                            originalFrames += CMSampleBufferGetNumSamples(pcm)
                        }
                    }
                }
                fence.retire()
                do { try adopted?.close() } catch { cleanup = false }
                do { try candidate?.abandon() } catch { cleanup = false }
                do { try original.close() } catch { cleanup = false }
                continuation.resume(returning: (originalFrames, replacementFrames, rolledBack, cleanup))
            }
        }
        retireAcceptanceLifetime(lifetime)
        return result
    }

    private func installAcceptanceLifetimeIfEmpty(_ lifetime: FiniteSuccessorLifetime) -> Bool {
        submittedLock.lock()
        defer { submittedLock.unlock() }
        guard submittedLifetime == nil else { return false }
        submittedLifetime = lifetime
        return true
    }

    // Detach only this exact lifetime. Cancellation is dispatched off UI.
    private func retireAcceptanceLifetime(_ lifetime: FiniteSuccessorLifetime) {
        submittedLock.lock()
        if submittedLifetime === lifetime { submittedLifetime = nil }
        submittedLock.unlock()
        let (active, pending) = lifetime.takeRetiredTokens()
        DispatchQueue.global(qos: .userInitiated).async {
            active?.cancel()
            pending?.cancel()
        }
    }

    // Reservation is installed before asynchronous format preparation so Stop
    // and replacement can revoke it even when no decoder has been adopted.
    private func reserveRecoveredLoad(_ lifetime: FiniteSuccessorLifetime) -> UInt64? {
        submittedLock.lock()
        defer { submittedLock.unlock() }
        guard submittedLifetime == nil else { return nil }
        recoveredControlGeneration &+= 1
        submittedLifetime = lifetime
        return recoveredControlGeneration
    }

    private func advanceRecoveredControlGeneration() -> FiniteSuccessorLifetime? {
        submittedLock.lock()
        defer { submittedLock.unlock() }
        recoveredControlGeneration &+= 1
        return submittedLifetime
    }

    private func matchesRecoveredControl(_ lifetime: FiniteSuccessorLifetime, generation: UInt64) -> Bool {
        submittedLock.lock()
        defer { submittedLock.unlock() }
        return submittedLifetime === lifetime && recoveredControlGeneration == generation
    }

    // Explicit experimental verified local owner load. Uses the real callback
    // loop, one buffer per readiness callback; no automatic remote replacement.
    @MainActor
    func loadRecoveredOwnerForAcceptance(
        verified: FiniteSourceIdentity.IdentityObservation,
        rate: Int32, epoch: UInt64, cancellation token: FiniteReadCancellation,
        replaceAfterFirstCommit: Bool = false, rejectReplacement: Bool = false
    ) async -> Bool {
        guard !token.isCancelled else { return false }
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        guard let generation = reserveRecoveredLoad(lifetime) else { return false }
        let formats = FiniteDecoderLease.FormatAvailability()
        let ready: Bool = await withCheckedContinuation { continuation in
            if !formats.start(completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: false)
            }
        }
        // The optional replacement plan owns the ready formats until it is consumed.
        guard ready, matchesRecoveredControl(lifetime, generation: generation), stamp.isCurrent else {
            formats.retire()
            retireAcceptanceLifetime(lifetime)
            return false
        }
        let producer = FiniteDecoderLease.Producer(availability: formats)
        let deadline = DispatchTime.now() + 2
        let lease: FiniteDecoderLease? = await withCheckedContinuation { continuation in
            if !producer.submit(verified: verified, stamp: stamp, epoch: epoch,
                                boundary: 0, rate: rate, deadline: deadline,
                                completion: { continuation.resume(returning: try? $0.get()) }) {
                continuation.resume(returning: nil)
            }
        }
        guard let lease else { formats.retire(); retireAcceptanceLifetime(lifetime); return false }
        let accepted: Bool = await withCheckedContinuation { continuation in
            queue.async {
                guard self.matchesRecoveredControl(lifetime, generation: generation), stamp.isCurrent,
                      let owner = try? lease.take(stamp: stamp, epoch: epoch, boundary: 0,
                                                  rate: rate, deadline: deadline) else {
                    DispatchQueue.global(qos: .userInitiated).async { try? lease.abandon() }
                    continuation.resume(returning: false)
                    return
                }
                guard self.matchesRecoveredControl(lifetime, generation: generation), stamp.isCurrent else {
                    DispatchQueue.global(qos: .userInitiated).async { try? owner.close() }
                    continuation.resume(returning: false)
                    return
                }
                self.reset()
                self.setPlaybackEpoch(epoch)
                self.finiteLifetime = lifetime
                self.finiteCancellation = token
                self.setPublicationStamp(stamp)
                self.recoveredSession = true
                self.recoveredGeneration = generation
                self.recoveredOwner = owner
                if replaceAfterFirstCommit {
                    self.recoveredReplacementPlan = RecoveredReplacementPlan(
                        verified: verified, rate: rate, formats: formats, reject: rejectReplacement)
                }
                self.recoveredFence = FiniteDecoderLease.PublicationFence(
                    stamp: stamp, epoch: epoch, rate: rate, boundary: 0)
                self.wantsToPlay = true
                self.publish(.loading)
                self.startRequesting()
                continuation.resume(returning: true)
            }
        }
        if !accepted || !replaceAfterFirstCommit { formats.retire() }
        if !accepted { retireAcceptanceLifetime(lifetime) }
        return accepted
    }

    private func enqueueRecoveredRefill(_ pcm: CMSampleBuffer, resumingAt: CMTime? = nil) -> Bool {
        let snapshot = publicationSnapshot()
        guard let stamp = snapshot.stamp, let fence = recoveredFence,
              let generation = recoveredGeneration, !recoveredFailed,
              matchesRecoveredControl(stamp.lifetime, generation: generation), finiteLifetime === stamp.lifetime,
              finiteCancellation === stamp.token else { return false }
        let first = !started
        let start = CMSampleBufferGetPresentationTimeStamp(pcm)
        let end = Self.endSeconds(of: pcm)
        let outputs = first ? AVAudioSession.sharedInstance().currentRoute.outputs : []
        diagnostics.emit("renderer.recoveredRefillPrepared epoch=\(snapshot.epoch)")
        submittedLock.lock()
        guard submittedLifetime === stamp.lifetime, recoveredControlGeneration == generation else {
            submittedLock.unlock()
            return false
        }
        let committed = fence.commit(pcm, stamp: stamp, epoch: snapshot.epoch, submit: { buffer in
            if first {
                self.started = true
                self.lastPCMRouteWasExternal = !outputs.isEmpty && outputs.contains {
                    $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
                }
                self.audioOutput.setRate(self.wantsToPlay ? 1 : 0, time: start)
            }
            self.audioOutput.enqueue(buffer)
            self.timelineEnd = end
            self.recoveredCommittedFrames += Int64(CMSampleBufferGetNumSamples(buffer))
            if let resumingAt, self.wantsToPlay {
                self.audioOutput.setRate(1, time: resumingAt)
            }
        })
        submittedLock.unlock()
        guard committed else { return false }
        finiteCommitObserver?(pcm, snapshot.epoch)
        if first, wantsToPlay { publish(.playing) }
        return true
    }

    // Invoked after an actual enqueue, on the owner queue. Freeze refill at
    // that exact committed frame; original remains authoritative until the
    // replacement's first PCM is accepted by the same publication fence.
    private func beginRecoveredReplacement(_ plan: RecoveredReplacementPlan) {
        let snapshot = publicationSnapshot()
        guard let stamp = snapshot.stamp, let original = recoveredOwner,
              let generation = recoveredGeneration, !recoveredFailed,
              matchesRecoveredControl(stamp.lifetime, generation: generation) else {
            plan.formats.retire()
            return
        }
        let boundary = recoveredCommittedFrames
        recoveredReplacementPending = true
        requesting = false
        audioOutput.stopRequestingMediaData()
        let producer = FiniteDecoderLease.Producer(availability: plan.formats)
        let deadline = DispatchTime.now() + 2
        let requested = plan.reject ? boundary + 1 : boundary
        let admitted = producer.submit(verified: plan.verified, stamp: stamp,
            epoch: snapshot.epoch, boundary: requested, rate: plan.rate, deadline: deadline) { result in
            self.queue.async {
                plan.formats.retire()
                let lease = try? result.get()
                let preparationCleanupFailed: Bool
                if case .failure(let error) = result {
                    preparationCleanupFailed = error is FiniteSourceIdentity.LeaseCleanupFailure
                } else { preparationCleanupFailed = false }
                guard self.recoveredOwner === original, self.recoveredReplacementPending,
                      self.matchesRecoveredControl(stamp.lifetime, generation: generation),
                      self.recoveredCommittedFrames == boundary, stamp.isCurrent else {
                    self.abandonRecoveredReplacement(lease, epoch: snapshot.epoch, boundary: boundary,
                                                     preparationCleanupFailed: preparationCleanupFailed)
                    if self.recoveredOwner === original {
                        self.failRecoveredRefill("Recovered replacement invalidated")
                    }
                    return
                }
                self.recoveredReplacementPending = false
                if preparationCleanupFailed {
                    self.abandonRecoveredReplacement(nil, epoch: snapshot.epoch, boundary: boundary,
                                                     preparationCleanupFailed: true)
                    self.failRecoveredRefill("Recovered replacement cleanup failed")
                    return
                }
                if let lease, self.audioOutput.isReadyForMoreMediaData,
                   let candidate = try? lease.take(stamp: stamp, epoch: snapshot.epoch,
                         boundary: boundary, rate: plan.rate, deadline: deadline) {
                    if let first = try? candidate.read(stamp: stamp, epoch: snapshot.epoch),
                       self.enqueueRecoveredRefill(first) {
                        self.recoveredOwner = candidate
                        self.closeRecoveredOwner(original)
                        self.diagnostics.emit("renderer.recoveredReplacement committed=true boundary=\(boundary)")
                    } else {
                        self.closeRecoveredOwner(candidate)
                        self.diagnostics.emit("renderer.recoveredReplacement committed=false boundary=\(boundary)")
                    }
                } else {
                    DispatchQueue.global(qos: .userInitiated).async { try? lease?.abandon() }
                    self.diagnostics.emit("renderer.recoveredReplacement committed=false boundary=\(boundary)")
                }
                guard self.matchesRecoveredControl(stamp.lifetime, generation: generation), stamp.isCurrent else {
                    self.failRecoveredRefill("Recovered replacement invalidated")
                    return
                }
                self.startRequesting()
            }
        }
        if admitted {
            // This diagnostic is emitted on the host queue after submission,
            // before any completion can adopt the candidate on that queue.
            diagnostics.emit("renderer.recoveredReplacementSubmitted epoch=\(snapshot.epoch) boundary=\(boundary)")
        } else {
            plan.formats.retire()
            recoveredReplacementPending = false
            diagnostics.emit("renderer.recoveredReplacement committed=false boundary=\(boundary)")
            startRequesting()
        }
    }

    private func abandonRecoveredReplacement(_ lease: FiniteDecoderLease?, epoch: UInt64, boundary: Int64,
                                             preparationCleanupFailed: Bool = false) {
        let diagnostics = self.diagnostics
        DispatchQueue.global(qos: .userInitiated).async {
            // A failed preparation may include a cleanup failure. Only
            // acknowledge a concrete lease close when it actually succeeds.
            guard let lease else {
                let result = preparationCleanupFailed ? "cleanupFailed" : "noLease"
                diagnostics.emit("renderer.recoveredReplacementRetired epoch=\(epoch) boundary=\(boundary) result=\(result)")
                return
            }
            do {
                try lease.abandon()
                diagnostics.emit("renderer.recoveredReplacementRetired epoch=\(epoch) boundary=\(boundary) result=closed")
            } catch {
                diagnostics.emit("renderer.recoveredReplacementRetired epoch=\(epoch) boundary=\(boundary) result=cleanupFailed")
            }
        }
    }

    private func closeRecoveredOwner(_ owner: FiniteDecoderLease.Owner) {
        let diagnostics = self.diagnostics
        DispatchQueue.global(qos: .userInitiated).async {
            do { try owner.close(); diagnostics.emit("renderer.recoveredRefillCleanup success=true") }
            catch { diagnostics.emit("renderer.recoveredRefillCleanup success=false") }
        }
    }

    private func retireRecoveredOwner() {
        recoveredReplacementPlan?.formats.retire()
        recoveredReplacementPlan = nil
        recoveredReplacementPending = false
        recoveredFence?.retire()
        recoveredFence = nil
        guard let owner = recoveredOwner else { return }
        recoveredOwner = nil
        closeRecoveredOwner(owner)
    }

    private func failRecoveredRefill(_ reason: String) {
        guard !recoveredFailed else { return }
        recoveredFailed = true
        wantsToPlay = false
        requesting = false
        audioOutput.stopRequestingMediaData()
        audioOutput.setRate(0, time: audioOutput.currentTime())
        audioOutput.flush()
        finishToken &+= 1
        retireRecoveredOwner()
        publish(.failed(reason))
    }

    // Owner-queue snapshot after a command, not a heap or acoustic oracle.
    @MainActor
    func finiteOwnerReleasedForAcceptance() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning:
                    self.decoder == nil && self.recoveredOwner == nil && self.finiteLifetime == nil
                    && self.finiteCancellation == nil && self.nextTrack == nil
                    && !self.requesting && !self.started && !self.wantsToPlay
                    && self.submittedSnapshot() == nil
                    && self.publicationSnapshot().stamp == nil)
            }
        }
    }

    private func appendCommittedOriginPCM(_ buffer: CMSampleBuffer, token: FiniteReadCancellation) {
        guard !token.isCancelled,
              let frames = finiteCommittedOriginFrames,
              let description = CMSampleBufferGetFormatDescription(buffer),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let rate = Int32(exactly: format.pointee.mSampleRate) else {
            tracksCommittedPrefix = false
            committedOriginProof = nil
            return
        }
        let count = Int64(CMSampleBufferGetNumSamples(buffer))
        // Drop the stored copy before mutating so the accumulator has one owner.
        var proof = committedOriginProof ?? FiniteDecoderLease.OriginProof(rate: rate)
        committedOriginProof = nil
        guard proof.frames == frames - count, proof.append(buffer) else {
            tracksCommittedPrefix = false
            return
        }
        committedOriginProof = proof
    }

    private func beginFiniteSourceRenewal(failure: String) -> Bool {
        guard let renewal = finiteSourceRenewal, let prefix = committedOriginPrefix() else { return false }
        let expectedLength: Int
        let expectedDigest: Data
        if let length = renewal.expectedLength, let digest = renewal.expectedDigest {
            expectedLength = length
            expectedDigest = digest
        } else if renewal.expectedLength == nil, renewal.expectedDigest == nil,
                  let original = decoder?.originalRepresentationMetadata {
            expectedLength = original.length
            expectedDigest = original.digest
        } else {
            diagnostics.emit("renderer.finiteRenewal skipped=originalIdentityUnavailable epoch=\(prefix.epoch)")
            return false
        }
        guard expectedLength > 0, expectedLength <= (16 << 20), expectedDigest.count == 32 else { return false }
        submittedLock.lock()
        let generation = recoveredControlGeneration
        submittedLock.unlock()
        guard canRecoverCommittedOrigin(prefix, generation: generation) else { return false }
        finiteSourceRenewal = nil
        let configuration = finiteConfiguration
        diagnostics.emit("renderer.finiteRenewal started epoch=\(prefix.epoch) frames=\(prefix.frames)")
        publish(.loading)
        finiteRenewalTask = Task.detached(priority: .userInitiated) { [weak self] in
            let verification = FiniteReadCancellation(boundedReceiveEnabled: true)
            let verified: FiniteSourceIdentity.IdentityObservation? = await withTaskCancellationHandler {
                guard !Task.isCancelled, let location = try? await renewal.resolve(), !Task.isCancelled,
                      let scheme = location.url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      prefix.stamp.isCurrent else { return nil }
                return FiniteSourceIdentity.observeIdentity(
                    url: location.url, headers: location.headers, configuration: configuration,
                    cancellation: verification, expectedLength: expectedLength,
                    expectedDigest: expectedDigest
                )
            } onCancel: {
                // Cancellation may wait on transport work. Keep it off the renderer queue.
                DispatchQueue.global(qos: .userInitiated).async { verification.cancel() }
            }
            guard !Task.isCancelled, let self else { return }
            if let verified, await self.recoverCommittedOriginForAcceptance(
                verified: verified, prefix: prefix, expectedGeneration: generation
            ) {
                self.diagnostics.emit("renderer.finiteRenewal committed epoch=\(prefix.epoch)")
                return
            }
            self.queue.async {
                guard self.canRecoverCommittedOrigin(prefix, generation: generation) else { return }
                self.finiteRenewalTask = nil
                self.diagnostics.emit("renderer.finiteRenewal failed epoch=\(prefix.epoch)")
                self.publish(.failed(failure))
            }
        }
        return true
    }

    // One verified recovery for a failed, unchanged finite playback session.
    // The producer prepares off-queue. Only the live renderer queue can adopt
    // the result, and the first recovered PCM must pass the publication fence.
    @MainActor
    func recoverCommittedOriginForAcceptance(
        verified: FiniteSourceIdentity.IdentityObservation,
        prefix: FiniteDecoderLease.CommittedPrefix,
        expectedGeneration: UInt64? = nil
    ) async -> Bool {
        guard verified.verdict == .match else { return false }
        return await withCheckedContinuation { continuation in
            queue.async {
                self.submittedLock.lock()
                let generation = self.recoveredControlGeneration
                self.submittedLock.unlock()
                guard expectedGeneration == nil || expectedGeneration == generation,
                      self.committedOriginRecovery == nil,
                      self.canRecoverCommittedOrigin(prefix, generation: generation) else {
                    continuation.resume(returning: false)
                    return
                }
                let recovery = UUID()
                self.committedOriginRecovery = recovery
                let producer = FiniteDecoderLease.Producer()
                let deadline = DispatchTime.now() + 2
                let admitted = producer.submit(verified: verified, prefix: prefix, deadline: deadline) { result in
                    self.queue.async {
                        let lease = try? result.get()
                        guard self.committedOriginRecovery == recovery else {
                            self.abandonRecoveredReplacement(lease, epoch: prefix.epoch, boundary: prefix.frames)
                            continuation.resume(returning: false)
                            return
                        }
                        self.committedOriginRecovery = nil
                        guard let lease else {
                            continuation.resume(returning: false)
                            return
                        }
                        let adopted = self.adoptCommittedOrigin(
                            lease, prefix: prefix, generation: generation, deadline: deadline
                        )
                        if !adopted {
                            self.abandonRecoveredReplacement(lease, epoch: prefix.epoch, boundary: prefix.frames)
                        }
                        continuation.resume(returning: adopted)
                    }
                }
                if !admitted {
                    self.committedOriginRecovery = nil
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private func canRecoverCommittedOrigin(_ prefix: FiniteDecoderLease.CommittedPrefix,
                                           generation: UInt64) -> Bool {
        let snapshot = publicationSnapshot()
        guard failedOriginRead, decoder != nil, started, !requesting,
              !recoveredSession, nextTrack == nil, currentTrackStart == 0,
              let stamp = snapshot.stamp, snapshot.epoch == prefix.epoch,
              stamp.lifetime === prefix.stamp.lifetime, stamp.token === prefix.stamp.token,
              finiteLifetime === stamp.lifetime, finiteCancellation === stamp.token,
              matchesRecoveredControl(stamp.lifetime, generation: generation), stamp.isCurrent,
              let proof = committedOriginProof, finiteCommittedOriginFrames == prefix.frames,
              proof.frames == prefix.frames, proof.rate == prefix.rate,
              proof.digest() == prefix.digest else { return false }
        return true
    }

    private func adoptCommittedOrigin(
        _ lease: FiniteDecoderLease, prefix: FiniteDecoderLease.CommittedPrefix,
        generation: UInt64, deadline: DispatchTime
    ) -> Bool {
        guard canRecoverCommittedOrigin(prefix, generation: generation),
              audioOutput.isReadyForMoreMediaData,
              let owner = try? lease.take(stamp: prefix.stamp, epoch: prefix.epoch,
                                          boundary: prefix.frames, rate: prefix.rate, deadline: deadline)
        else { return false }
        let fence = FiniteDecoderLease.PublicationFence(
            stamp: prefix.stamp, epoch: prefix.epoch, rate: prefix.rate, boundary: prefix.frames
        )
        recoveredFence = fence
        recoveredGeneration = generation
        recoveredCommittedFrames = prefix.frames
        let frontier = CMTime(value: prefix.frames, timescale: prefix.rate)
        let clock = audioOutput.currentTime()
        let resumeTime = clock.isNumeric && CMTimeCompare(clock, frontier) < 0 ? clock : frontier
        guard let first = try? owner.read(stamp: prefix.stamp, epoch: prefix.epoch),
              enqueueRecoveredRefill(first, resumingAt: resumeTime) else {
            fence.retire()
            recoveredFence = nil
            recoveredGeneration = nil
            recoveredCommittedFrames = 0
            closeRecoveredOwner(owner)
            return false
        }
        recoveredOwner = owner
        recoveredSession = true
        finiteCommittedOriginFrames = nil
        decoder?.close()
        decoder = nil
        if PlaybackLivenessPolicy.shouldPublishPlaying(
            hasPCM: started,
            wantsPlay: wantsToPlay,
            started: started
        ) {
            publish(.playing)
        }
        startRequesting()
        return true
    }

    private func committedOriginPrefix() -> FiniteDecoderLease.CommittedPrefix? {
        let snapshot = publicationSnapshot()
        guard let stamp = snapshot.stamp, stamp.isCurrent, finiteCancellation === stamp.token,
              let proof = committedOriginProof, proof.frames > 0,
              proof.frames == finiteCommittedOriginFrames else { return nil }
        return .init(stamp: stamp, epoch: snapshot.epoch, frames: proof.frames,
                     rate: proof.rate, digest: proof.digest())
    }

    @MainActor
    func committedOriginPrefixForAcceptance() async -> FiniteDecoderLease.CommittedPrefix? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.committedOriginPrefix()) }
        }
    }

    @MainActor
    func finiteOriginFramesForAcceptance() async -> Int64? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let stamp = self.publicationSnapshot().stamp, stamp.isCurrent,
                      self.finiteCancellation === stamp.token else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: self.finiteCommittedOriginFrames)
            }
        }
    }

    func setFiniteCommitObserver(_ observer: (@Sendable (CMSampleBuffer, UInt64) -> Void)?) {
        queue.async { [weak self] in self?.finiteCommitObserver = observer }
    }

    /// FFmpeg JOC passthrough decision for the active finite decoder.
    var eac3JOCPassthrough: Bool {
        queue.sync { decoder?.eac3JOCPassthrough ?? false }
    }

    /// True when the successor decoder is already open and ready to promote.
    /// A pending preload is intentionally not reported as prepared.
    var hasPreparedNext: Bool {
        queue.sync { nextTrack != nil }
    }

    func enqueueNext(_ track: ApoloTrack) {
        guard let lifetime = submittedSnapshot(), let reservation = lifetime.reserve() else { return }
        queue.async { [weak self] in
            guard let self, !self.isLive, self.finiteLifetime === lifetime,
                  lifetime.isPending(reservation) else { return }
            if self.recoveredSession {
                lifetime.discard(reservation)
                return
            }
            self.nextTrackGeneration &+= 1
            let generation = self.nextTrackGeneration
            self.closePreparedNext()

            let box = DecoderPreload(
                track: track,
                token: reservation,
                generation: generation,
                diagnostics: self.diagnostics,
                configuration: self.finiteConfiguration,
                equalizer: self.equalizer,
                limiterEnabled: self.limiterEnabled,
                gainDB: track.effectiveGainDB
            )
            self.preloadQueue.async { [weak self] in
                guard let self else {
                    box.decoder.close()
                    return
                }
                do {
                    try box.decoder.open(
                        url: box.track.url,
                        httpHeaders: box.track.httpHeaders,
                        diagnostics: box.diagnostics,
                        finiteCancellation: box.token,
                        sessionConfiguration: box.configuration
                    )
                } catch {
                    self.queue.async {
                        box.decoder.close()
                        lifetime.discard(box.token)
                    }
                    return
                }
                self.queue.async { [weak self] in
                    guard let self else {
                        box.decoder.close()
                        return
                    }
                    guard self.nextTrackGeneration == box.generation,
                          self.finiteLifetime === lifetime,
                          lifetime.isPending(box.token),
                          !self.isLive,
                          !self.recoveredSession else {
                        box.decoder.close()
                        lifetime.discard(box.token)
                        return
                    }
                    self.nextTrack = PreparedNext(
                        track: box.track,
                        token: box.token,
                        decoder: box.decoder,
                        generation: box.generation
                    )
                    self.finishToken &+= 1
                    if !self.requesting {
                        self.started = false
                        self.startRequesting()
                    }
                }
            }
        }
    }

    func clearNext() {
        submittedSnapshot()?.clearPending()
        queue.async { [weak self] in
            guard let self else { return }
            self.nextTrackGeneration &+= 1
            self.closePreparedNext()
        }
    }

    /// Closes and drops a pre-opened successor. Must run on `queue`; a late
    /// preload that is not yet published is invalidated by generation instead.
    private func closePreparedNext() {
        guard let prepared = nextTrack else { return }
        nextTrack = nil
        prepared.decoder.close()
    }

    /// Opens the next source on the running synchronizer and hands it the
    /// timeline position the previous track ended at. Returns false when the
    /// source cannot be opened.
    private func start(next track: ApoloTrack, reservation: FiniteReadCancellation) -> Bool {
        cancelDedicatedReadIfNeeded()
        guard let lifetime = finiteLifetime, lifetime.isPending(reservation) else {
            closePreparedNext()
            return false
        }
        var promoted = false
        defer { if !promoted { lifetime.discard(reservation) } }

        let prepared: PreparedNext?
        if let candidate = nextTrack, candidate.token === reservation {
            prepared = candidate
            nextTrack = nil
        } else {
            prepared = nil
            closePreparedNext()
        }

        let decoder: AudioDecoder
        if let prepared {
            decoder = prepared.decoder
        } else {
            decoder = AudioDecoder()
            decoder.processingSettings = equalizer
            decoder.limiterEnabled = limiterEnabled
            decoder.trackGainDB = track.effectiveGainDB
            do {
                try decoder.open(
                    url: track.url,
                    httpHeaders: track.httpHeaders,
                    diagnostics: diagnostics,
                    finiteCancellation: reservation,
                    sessionConfiguration: finiteConfiguration
                )
            } catch {
                decoder.close()
                return false
            }
        }
        decoder.startOffsetSeconds = max(
            timelineEnd,
            audioOutput.currentTime().seconds
        )

        // Validate the first buffer before touching the active decoder or
        // promoting the token. A failed pre-opened successor must leave the
        // old decoder and publication state untouched.
        let first: CMSampleBuffer
        do {
            guard let buffer = try decoder.readNextBuffer(),
                  !stopCancelledFiniteRead() else {
                decoder.close()
                return false
            }
            first = buffer
        } catch {
            decoder.close()
            return false
        }

        if let pcmOutput = audioOutput as? PCMHostAudioOutput {
            let outgoingFormat = self.decoder?.pcmFormat ?? .stereo48k
            let incomingFormat = decoder.pcmFormat
            let rate = Int32(max(1, min(outgoingFormat.sampleRate, incomingFormat.sampleRate)))
            let outgoingEnd = Int64((timelineEnd * Double(rate)).rounded())
            let incomingStart = Int64((decoder.startOffsetSeconds * Double(rate)).rounded())
            let decision = PCMBoundaryPlanner.decide(
                outgoing: outgoingFormat,
                incoming: incomingFormat,
                deltaSamples: Int(incomingStart - outgoingEnd),
                detectorRejected: false,
                nextReady: true
            )
            pcmOutput.prepareBoundary(decision)
        }

        guard lifetime.promote(reservation) else {
            decoder.close()
            return false
        }
        promoted = true
        self.decoder?.close()
        self.decoder = decoder
        self.finiteCommittedOriginFrames = nil
        self.finiteCancellation = reservation
        self.trackGainDB = track.effectiveGainDB
        self.setTrackStart(decoder.startOffsetSeconds)
        self.finishToken &+= 1
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: reservation)
        self.setPublicationStamp(stamp)
        self.awaitingSuccessorPCM = true
        guard stamp.isCurrent else { return false }
        enqueueDecoded(first)
        diagnostics.emit("renderer.finiteSuccessorCommitted epoch=\(currentPlaybackEpoch)")
        if stamp.isCurrent { onTrackChange(track, currentPlaybackEpoch, stamp) }
        return true
    }

    private func reset() {
        let measured = finiteCancellation != nil
        let epoch = measured ? currentPlaybackEpoch : 0
        let hadDecoder = decoder != nil
        let begin = measured ? DispatchTime.now().uptimeNanoseconds : 0
        let retiringDecoder = detachDedicatedReadForReset()
        isLive = false
        requesting = false
        audioOutput.stopRequestingMediaData()
        audioOutput.flush()
        let flushed = measured ? DispatchTime.now().uptimeNanoseconds : 0
        audioOutput.setRate(0, time: .zero)
        if let retiringDecoder {
            decodeQueue.async { retiringDecoder.close() }
        } else {
            decoder?.close()
        }
        decoder = nil
        retireRecoveredOwner()
        recoveredSession = false
        recoveredFailed = false
        recoveredGeneration = nil
        recoveredCommittedFrames = 0
        finiteCommittedOriginFrames = nil
        let closed = measured ? DispatchTime.now().uptimeNanoseconds : 0
        // Retiring a host must also cancel a successor preload reservation
        // that has not been promoted yet. Leaving that token alive lets a
        // blocked HTTP open outlive reset/replace and can stall teardown or
        // the next load (the flaky ReplaceDuringBlockedOpen timeout).
        finiteLifetime?.invalidate()
        finiteCancellation = nil
        finiteLifetime = nil
        awaitingSuccessorPCM = false
        setPublicationStamp(nil)
        started = false
        didFinish = false
        wantsToPlay = false
        lastPCMRouteWasExternal = false
        awaitingManualRouteRecovery = false
        nextTrackGeneration &+= 1
        closePreparedNext()
        timelineEnd = 0
        setTrackStart(0)
        finishToken &+= 1
        if measured {
            let end = DispatchTime.now().uptimeNanoseconds
            diagnostics.emit("renderer.finiteReset epoch=\(epoch) beginNs=\(begin) flushReturnedNs=\(flushed) closeReturnedNs=\(closed) endNs=\(end) hadDecoder=\(hadDecoder ? 1 : 0)")
        }
    }

    private static func endSeconds(of buffer: CMSampleBuffer) -> TimeInterval {
        let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        let duration = CMSampleBufferGetDuration(buffer)
        if duration.isNumeric, duration.seconds > 0 {
            return start + duration.seconds
        }

        var rate = 48_000.0
        var frames = Double(CMSampleBufferGetNumSamples(buffer))
        if let format = CMSampleBufferGetFormatDescription(buffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
            rate = asbd.pointee.mSampleRate
            if asbd.pointee.mFormatID != kAudioFormatLinearPCM {
                frames = Double(asbd.pointee.mFramesPerPacket)
            }
        }
        guard rate > 0 else { return start }
        return start + frames / rate
    }

    private func publish(_ state: PlaybackState) {
        // The engine also validates the epoch on MainActor delivery. Do not
        // invoke external callbacks while the cancellation lock is held.
        guard finiteCancellation?.isCancelled != true else { return }
        // A flushed/empty renderer must not claim acoustic playback. The
        // first freshly enqueued PCM sets `started` and publishes playing.
        if state == .playing, !started { return }
        let snapshot = publicationSnapshot()
        guard snapshot.stamp?.isCurrent != false else { return }
        onState(state, snapshot.epoch, snapshot.stamp)
    }

    private static func describe(_ error: Error) -> String {
        if let apolo = error as? ApoloError {
            switch apolo {
            case .openFailed(let code):
                return "Could not open the stream (\(code))"
            case .readFailed(let code):
                return "Could not read the stream (\(code))"
            case .decodeFailed(let code):
                return "Could not decode audio (\(code))"
            case .unsupportedFormat:
                return "Unsupported audio format"
            case .noAudioTrack:
                return "No audio track"
            case .playbackUnavailable:
                return "Playback unavailable"
            }
        }
        return error.localizedDescription
    }
}
