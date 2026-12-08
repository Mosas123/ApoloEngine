import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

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
                                           boundedReceiveEnabled: active?.boundedReceiveEnabled == true)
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

// G2.2: recover #304–314's independent replay worker without replacing the
// current finite host owner. First increment returns only a scoped PCM parcel;
// a live decoder/file lease must be integrated separately before host adoption.
final class FiniteReplayPreparation: @unchecked Sendable {
    // Generic one-shot gate: tests exercise the exact production parcel policy
    // with a value and an explicit monotonic instant, without creating PCM.
    final class ParcelGate<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Value?
        let boundary: Int64
        let rate: Int32
        private let preparedStamp: FinitePublicationStamp
        private let preparedEpoch: UInt64
        private let expires: DispatchTime

        init(first: Value, boundary: Int64, rate: Int32,
             stamp: FinitePublicationStamp, epoch: UInt64, expires: DispatchTime) {
            self.first = first
            self.boundary = boundary
            self.rate = rate
            self.preparedStamp = stamp
            self.preparedEpoch = epoch
            self.expires = expires
        }

        // Consume even when rejected. The owner still needs the final enqueue fence.
        // Sample the clock after consumption, as in the previous parcel.
        func take(stamp: FinitePublicationStamp, epoch: UInt64, expectedBoundary: Int64,
                  expectedRate: Int32, deadline: DispatchTime,
                  now: () -> DispatchTime = { DispatchTime.now() }) -> Value? {
            lock.lock()
            let value = first
            first = nil
            lock.unlock()
            guard preparedStamp.lifetime === stamp.lifetime, preparedStamp.token === stamp.token,
                  preparedEpoch == epoch, boundary == expectedBoundary, rate == expectedRate,
                  now() < min(expires, deadline), stamp.isCurrent else { return nil }
            return value
        }
    }

    final class Parcel: @unchecked Sendable {
        private let gate: ParcelGate<CMSampleBuffer>
        var boundary: Int64 { gate.boundary }
        var rate: Int32 { gate.rate }

        fileprivate init(first: CMSampleBuffer, boundary: Int64, rate: Int32,
                         stamp: FinitePublicationStamp, epoch: UInt64, expires: DispatchTime) {
            gate = ParcelGate(first: first, boundary: boundary, rate: rate,
                              stamp: stamp, epoch: epoch, expires: expires)
        }

        func take(stamp: FinitePublicationStamp, epoch: UInt64, expectedBoundary: Int64,
                  expectedRate: Int32, deadline: DispatchTime) -> CMSampleBuffer? {
            gate.take(stamp: stamp, epoch: epoch, expectedBoundary: expectedBoundary,
                      expectedRate: expectedRate, deadline: deadline)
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

    enum Outcome: String, Sendable {
        case prepared, invalidInput, retired, expired, busy, fixtureMismatch
        case endOfStream, timelineMismatch, unaligned, readLimit, ioOrDecoderError, formatUnavailable
    }

    struct Observation: Sendable {
        let outcome: Outcome
        let phase: String
        let elapsedMs: Double
        let queueMs: Double
        let materializedMs: Double?
        let openedMs: Double?
        let adoptedMs: Double?
        let decodedMs: Double?
        let cleanupMs: Double?
        let reads: Int
        let errorType: String?
    }

    private let queue = DispatchQueue(label: "com.apolo.engine.g22.prepare", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false

    // One active preparation per worker; no unbounded pending queue.
    // Deadline begins at submission, cancellation cooperative between FFmpeg calls.
    @discardableResult
    func prepare(
        verified: FiniteSourceIdentity.IdentityObservation, rate: Int32,
        boundary: Int64, stamp: FinitePublicationStamp, epoch: UInt64, deadline: DispatchTime,
        precreatedFormat: AudioDecoder.ReplayPCMFormat? = nil,
        formatAvailability: FormatAvailability? = nil,
        observe: @escaping @Sendable (Observation) -> Void = { _ in },
        completion: @escaping @Sendable (Parcel?) -> Void
    ) -> Bool {
        let submitted = DispatchTime.now()
        func reject(_ outcome: Outcome) -> Bool {
            observe(Observation(outcome: outcome, phase: "admission",
                elapsedMs: Self.ms(submitted), queueMs: 0, materializedMs: nil,
                openedMs: nil, adoptedMs: nil, decodedMs: nil, cleanupMs: nil,
                reads: 0, errorType: nil))
            return false
        }
        guard [44_100, 48_000].contains(rate), boundary >= 0,
              boundary <= 1_048_576 else { return reject(.invalidInput) }
        guard precreatedFormat == nil || precreatedFormat?.rate == rate else { return reject(.invalidInput) }
        guard stamp.isCurrent else { return reject(.retired) }
        guard DispatchTime.now() < deadline else { return reject(.expired) }
        let selectedFormat: AudioDecoder.ReplayPCMFormat?
        if let formatAvailability {
            guard precreatedFormat == nil else { return reject(.invalidInput) }
            guard let ready = formatAvailability.readyFormat(rate: rate) else { return reject(.formatUnavailable) }
            selectedFormat = ready
        } else {
            selectedFormat = precreatedFormat
        }
        lock.lock()
        guard !busy else { lock.unlock(); return reject(.busy) }
        busy = true
        lock.unlock()
        let limit = min(deadline, submitted + 2)
        queue.async {
            let (prepared, observation) = Self.replay(verified: verified, rate: rate, boundary: boundary,
                stamp: stamp, epoch: epoch, deadline: limit, submitted: submitted,
                precreatedFormat: selectedFormat)
            self.lock.lock()
            self.busy = false
            self.lock.unlock()
            observe(observation)
            completion(prepared)
        }
        return true
    }

    private static func ms(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func replay(
        verified: FiniteSourceIdentity.IdentityObservation, rate: Int32,
        boundary: Int64, stamp: FinitePublicationStamp, epoch: UInt64, deadline: DispatchTime,
        submitted: DispatchTime, precreatedFormat: AudioDecoder.ReplayPCMFormat?
    ) -> (Parcel?, Observation) {
        let cancellation = stamp.token
        let entered = DispatchTime.now()
        let queueMs = Double(entered.uptimeNanoseconds - submitted.uptimeNanoseconds) / 1_000_000
        var outcome: Outcome = .ioOrDecoderError
        var phase = "queue"
        var materialized: Double?, opened: Double?, adopted: Double?, decoded: Double?, cleanup: Double?
        var reads = 0
        var errorType: String?
        func allowed() -> Bool {
            if !stamp.isCurrent { outcome = .retired; return false }
            if DispatchTime.now() >= deadline { outcome = .expired; return false }
            return true
        }
        func finish(_ parcel: Parcel?) -> (Parcel?, Observation) {
            (parcel, Observation(outcome: outcome, phase: phase, elapsedMs: ms(submitted),
                queueMs: queueMs, materializedMs: materialized, openedMs: opened,
                adoptedMs: adopted, decodedMs: decoded, cleanupMs: cleanup,
                reads: reads, errorType: errorType))
        }
        guard allowed() else { return finish(nil) }
        do {
            phase = "materialize"
            let prepared: Parcel? = try FiniteSourceIdentity.withVerifiedLocalFile(
                verified, ext: "flac", cancellation: cancellation
            ) { file in
                materialized = ms(entered)
                guard allowed() else { return nil }
                phase = "open"
                let fresh = AudioDecoder()
                fresh.processingSettings = .flat
                fresh.limiterEnabled = false
                fresh.trackGainDB = 0
                defer { fresh.close() }
                let source = try OpenedSource.open(url: file)
                defer { source.close() }
                opened = ms(entered)
                guard allowed() else { return nil }
                guard source.info.audioTracks.first?.sampleRate == Int(rate),
                      source.info.audioTracks.first?.channels == 2,
                      source.info.audioTracks.first?.codec == "flac" else {
                    outcome = .fixtureMismatch
                    return nil
                }
                phase = "adopt"
                try fresh.adopt(source)
                fresh.replayPCMFormat = precreatedFormat
                adopted = ms(entered)
                phase = "decode"
                var replayed: Int64 = 0
                // Reuse the exact-frame replay rule and 1024-read cap from #304.
                for _ in 0..<1024 {
                    guard allowed() else { return nil }
                    reads += 1
                    // Trace only the first read of this experimental worker.
                    // Buffer a bounded number of events and print after the call.
                    var events: [(String, UInt64, UInt64, UInt64, UInt64)] = []
                    if reads == 1 {
                        fresh.replayReadTrace = { stage, start, end, cpuStart, cpuEnd in
                            if events.count < 64 { events.append((stage, start, end, cpuStart, cpuEnd)) }
                        }
                    }
                    defer { fresh.replayReadTrace = nil }
                    let next = try fresh.readNextBuffer()
                    fresh.replayReadTrace = nil
                    decoded = ms(entered)
                    for (stage, start, end, cpuStart, cpuEnd) in events {
                        let wall = Double(end - start) / 1_000_000
                        let cpu = cpuStart > 0 && cpuEnd >= cpuStart ? String(Double(cpuEnd - cpuStart) / 1_000_000) : "unavailable"
                        print("G22_NATIVE_READ stage=\(stage) wallMs=\(wall) threadCpuMs=\(cpu) startNs=\(start) endNs=\(end)")
                    }
                    guard allowed() else { return nil }
                    guard let buffer = next else { outcome = .endOfStream; return nil }
                    let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                    let frames = Int64(CMSampleBufferGetNumSamples(buffer))
                    guard frames > 0,
                          CMTimeCompare(pts, CMTime(value: replayed, timescale: rate)) == 0 else {
                        outcome = .timelineMismatch
                        return nil
                    }
                    if replayed == boundary {
                        outcome = .prepared
                        phase = "cleanup"
                        return Parcel(first: buffer, boundary: boundary, rate: rate,
                                      stamp: stamp, epoch: epoch, expires: deadline)
                    }
                    guard frames <= boundary - replayed else { outcome = .unaligned; return nil }
                    replayed += frames
                }
                outcome = .readLimit
                return nil
            }
            cleanup = ms(entered)
            if prepared != nil { phase = "cleanup" }
            return finish(allowed() ? prepared : nil)
        } catch {
            errorType = String(reflecting: type(of: error))
            if allowed() { outcome = .ioOrDecoderError }
            return finish(nil)
        }
    }
}

/// libavcodec -> `AVSampleBufferAudioRenderer` playback host.
///
/// The decoder and the renderer plumbing live on one serial queue; the public
/// methods only hop onto it. State and time callbacks are `@Sendable`, so the
/// caller can bounce them to the main actor.
final class LibavcodecAudioHost: @unchecked Sendable {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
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

    private var decoder: AudioDecoder?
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
    private var wantsToPlay = false
    private var equalizer = EqualizerSettings.flat
    private var limiterEnabled = true
    private var trackGainDB: Double = 0
    private var nextTrack: (track: ApoloTrack, token: FiniteReadCancellation)?
    private var timelineEnd: TimeInterval = 0
    /// Absolute synchronizer position where the current track starts. The
    /// public time is always relative to it, even after gapless switches.
    private var trackStart: TimeInterval = 0
    private let timelineLock = NSLock()
    private var finishToken: UInt64 = 0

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
        diagnostics: AudioDiagnostics = AudioDiagnostics()
    ) {
        self.onState = onState
        self.onTime = onTime
        self.onTrackChange = onTrackChange
        self.diagnostics = diagnostics
        synchronizer.addRenderer(renderer)
        // Delay the initial rate change until AVFoundation has buffered enough
        // audio for a reliable start. Without this, the media clock can run
        // ahead of the very first PCM and make the intro sound clipped.
        // This applies to resumed/seeking playback too, without adding
        // synthetic silence or changing sample timestamps.
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = true
        // Apple can automatically flush queued samples during rate changes.
        // Observe without changing playback yet; the iPhone A/B logs can show
        // whether a flush is correlated with the clipped initial transient.
        automaticFlushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer,
            queue: nil
        ) { [weak self] notification in
            let seconds = (notification.userInfo?[AVSampleBufferAudioRendererFlushTimeKey]
                as? NSValue)?.timeValue.seconds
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
            }
        }
        timeObserver = synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self, time.isNumeric else { return }
            let snapshot = self.publicationSnapshot()
            // A queued periodic tick may have been generated before a gapless
            // switch. For finite sources sample the current clock after the
            // identity snapshot, then reject if that identity retired.
            let seconds = snapshot.stamp == nil ? time.seconds : self.synchronizer.currentTime().seconds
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
        guard observedEpoch == currentPlaybackEpoch,
              finiteCancellation?.isCancelled != true,
              publicationSnapshot().stamp?.isCurrent != false,
              !isLive, decoder != nil, started else { return }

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
            synchronizer.setRate(0, time: synchronizer.currentTime())
            renderer.stopRequestingMediaData()
            requesting = false
            renderer.flush()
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
                  clock: synchronizer.currentTime().seconds,
                  trackStart: currentTrackStart
              ) else { return false }
        let absolute = currentTrackStart + relative
        synchronizer.setRate(0, time: synchronizer.currentTime())
        renderer.stopRequestingMediaData()
        requesting = false
        do {
            try decoder.seek(to: relative)
            guard acceptsControl(lifetime: lifetime) else { return false }
            // Apple recommends an explicit flush on the enqueue queue after
            // an automatic flush to discard any stranded future samples.
            renderer.flush()
            started = false
            timelineEnd = absolute
            finishToken &+= 1
            synchronizer.setRate(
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
        let seconds = synchronizer.currentTime().seconds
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
        get { renderer.volume }
        set { renderer.volume = newValue }
    }

    func load(url: URL, httpHeaders: [String: String], epoch: UInt64 = 0,
              finiteCancellation: FiniteReadCancellation? = nil,
              sessionConfiguration: URLSessionConfiguration = .default) {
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
        sessionConfiguration: URLSessionConfiguration = .default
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
            self.wantsToPlay = true
            if self.awaitingManualRouteRecovery {
                guard self.reprimeAtCurrentClock(reason: "manualPlay") else {
                    return
                }
            } else if self.started {
                self.synchronizer.setRate(1, time: self.synchronizer.currentTime())
            }
            self.publish(.playing)
            self.startRequesting()
        }
    }

    func pause() {
        let lifetime = submittedSnapshot()
        queue.async { [weak self] in
            guard let self, self.acceptsControl(lifetime: lifetime) else { return }
            self.wantsToPlay = false
            if self.started {
                self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
            }
            self.publish(.paused)
        }
    }

    func seek(to seconds: TimeInterval) {
        let lifetime = submittedSnapshot()
        let observed = publicationSnapshot().stamp
        // During initial load there may not yet be a published stamp. The
        // submitted lifetime still identifies that queued source. Once a
        // stamp exists, a relative seek belongs to that exact track.
        let stamp = observed?.lifetime === lifetime ? observed : nil
        queue.async { [weak self] in
            guard let self, self.acceptsControl(lifetime: lifetime),
                  stamp?.isCurrent != false, let decoder = self.decoder else { return }
            do {
                let relativeTarget = max(0, seconds)
                let target = self.currentTrackStart + relativeTarget
                try decoder.seek(to: relativeTarget)
                guard self.acceptsControl(lifetime: lifetime), stamp?.isCurrent != false else { return }
                self.awaitingManualRouteRecovery = false
                // Never run the synchronizer across an empty flushed renderer:
                // the old code resumed rate=1 here, before the first new PCM.
                // First PCM now re-arms playback with the preroll gate.
                self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
                self.renderer.flush()
                self.started = false
                self.timelineEnd = target
                self.finishToken &+= 1
                self.synchronizer.setRate(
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
        queue.async { [weak self] in
            guard let self else { return }
            self.equalizer = equalizer
            self.limiterEnabled = limiterEnabled
            self.trackGainDB = trackGainDB
            self.decoder?.updateProcessing(
                settings: equalizer,
                limiterEnabled: limiterEnabled,
                trackGainDB: trackGainDB
            )
        }
    }

    private func startRequesting() {
        guard !requesting, decoder != nil,
              finiteCancellation?.isCancelled != true else { return }
        requesting = true
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            self?.provideMoreMedia()
        }
    }

    // Cancellation is not EOF or a decoder failure. These cooperative checks
    // are complemented by the final finite PCM commit fence below.
    private func stopCancelledFiniteRead() -> Bool {
        guard finiteCancellation?.isCancelled == true else { return false }
        requesting = false
        renderer.stopRequestingMediaData()
        return true
    }

    private func provideMoreMedia() {
        // One buffer per callback. The renderer calls this again as soon as
        // it wants more, so control commands queued on this serial queue
        // (pause, seek, load) run between refill steps instead of waiting for
        // a long burst to finish.
        guard !stopCancelledFiniteRead(), renderer.isReadyForMoreMediaData else { return }
        guard let decoder else {
            requesting = false
            return
        }

        let buffer: CMSampleBuffer?
        let readStarted = DispatchTime.now().uptimeNanoseconds
        let beforeClock = synchronizer.currentTime().seconds
        let beforeAhead = max(0, timelineEnd - beforeClock)
        do {
            buffer = try decoder.readNextBuffer()
        } catch {
            if stopCancelledFiniteRead() { return }
            diagnostics.emit(
                "renderer.decodeFailure epoch=\(currentPlaybackEpoch) "
                    + "readMs=\(AudioDiagnostics.elapsedMs(since: readStarted)) "
                    + "clock=\(String(format: "%.3f", beforeClock)) "
                    + "ahead=\(String(format: "%.3f", beforeAhead))"
            )
            requesting = false
            renderer.stopRequestingMediaData()
            synchronizer.setRate(0, time: synchronizer.currentTime())
            publish(.failed(Self.describe(error)))
            return
        }

        if stopCancelledFiniteRead() { return }
        let readMs = AudioDiagnostics.elapsedMs(since: readStarted)
        if readMs >= 120, !isLive {
            let afterClock = synchronizer.currentTime().seconds
            diagnostics.emit(
                "renderer.slowDecode epoch=\(currentPlaybackEpoch) ms=\(readMs) "
                    + "aheadBefore=\(String(format: "%.3f", beforeAhead)) "
                    + "aheadAfter=\(String(format: "%.3f", max(0, timelineEnd - afterClock))) "
                    + "sample=\(buffer == nil ? "eof" : "pcm")"
            )
        }
        if let buffer {
            enqueueDecoded(buffer)
            return
        }

        if isLive {
            // Indefinite stations must not complete the track or auto-advance
            // a song queue when a decoder reports EOF.
            requesting = false
            renderer.stopRequestingMediaData()
            synchronizer.setRate(0, time: synchronizer.currentTime())
            publish(.failed("Live stream ended"))
            return
        }

        if stopCancelledFiniteRead() { return }
        if let next = nextTrack {
            nextTrack = nil
            if start(next: next.track, reservation: next.token) {
                guard !stopCancelledFiniteRead() else { return }
                if let newDecoder = self.decoder,
                   let first = try? newDecoder.readNextBuffer(),
                   !stopCancelledFiniteRead() {
                    enqueueDecoded(first)
                }
                return
            }
        }

        if stopCancelledFiniteRead() { return }
        diagnostics.emit(
            "renderer.decoderEOF epoch=\(currentPlaybackEpoch) "
                + "clock=\(String(format: "%.3f", synchronizer.currentTime().seconds)) "
                + "timelineEnd=\(String(format: "%.3f", timelineEnd)) "
                + "remaining=\(String(format: "%.3f", max(0, timelineEnd - synchronizer.currentTime().seconds))) "
                + "wantsPlay=\(wantsToPlay)"
        )
        requesting = false
        renderer.stopRequestingMediaData()
        // The renderer still holds enqueued audio. Do not stop the clock now
        // or the tail of every track is cut. Finish once the last queued
        // buffer should have played.
        let remaining = max(
            0,
            timelineEnd - synchronizer.currentTime().seconds
        )
        finishToken &+= 1
        let token = finishToken
        let finiteAtEOF = finiteCancellation
        let epochAtEOF = currentPlaybackEpoch
        diagnostics.emit(
            "renderer.finishScheduled epoch=\(currentPlaybackEpoch) "
                + "remaining=\(String(format: "%.3f", remaining)) token=\(token)"
        )
        queue.asyncAfter(deadline: .now() + remaining + 0.3) { [weak self] in
            guard let self, self.finishToken == token,
                  self.currentPlaybackEpoch == epochAtEOF,
                  self.finiteCancellation === finiteAtEOF,
                  finiteAtEOF?.isCancelled != true else { return }
            self.diagnostics.emit(
                "renderer.finishFired epoch=\(self.currentPlaybackEpoch) "
                    + "clock=\(String(format: "%.3f", self.synchronizer.currentTime().seconds)) "
                    + "timelineEnd=\(String(format: "%.3f", self.timelineEnd)) "
                    + "ahead=\(String(format: "%.3f", max(0, self.timelineEnd - self.synchronizer.currentTime().seconds))) "
                    + "wantsPlay=\(self.wantsToPlay)"
            )
            if let finiteAtEOF {
                let clock = self.synchronizer.currentTime()
                guard finiteAtEOF.beginActive() else { return }
                self.synchronizer.setRate(0, time: clock)
                finiteAtEOF.endActive()
            } else {
                self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
            }
            self.publish(.finished)
        }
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
                        + "clockBefore=\(String(format: "%.3f", synchronizer.currentTime().seconds)) "
                        + "wantsPlay=\(wantsToPlay) "
                        + "prerollGate=\(synchronizer.delaysRateChangeUntilHasSufficientMediaData)"
                )
            }
            synchronizer.setRate(wantsToPlay ? 1 : 0, time: start)
            if isLive && wantsToPlay {
                publish(.playing)
            }
        }
        timelineEnd = max(timelineEnd, Self.endSeconds(of: buffer))
        renderer.enqueue(buffer)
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
                + "clockBefore=\(String(format: "%.3f", synchronizer.currentTime().seconds)) "
                + "wantsPlay=\(wantsToPlay) "
                + "prerollGate=\(synchronizer.delaysRateChangeUntilHasSufficientMediaData)"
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
            let beforeRate = DispatchTime.now().uptimeNanoseconds
            synchronizer.setRate(wantsToPlay ? 1 : 0, time: start)
            rateNs = DispatchTime.now().uptimeNanoseconds - beforeRate
        }
        timelineEnd = max(timelineEnd, end)
        let beforeEnqueue = measured ? DispatchTime.now().uptimeNanoseconds : 0
        renderer.enqueue(buffer)
        let afterEnqueue = measured ? DispatchTime.now().uptimeNanoseconds : 0
        awaitingSuccessorPCM = false
        let committed = measured ? DispatchTime.now().uptimeNanoseconds : 0
        token.endActive()
        if measured {
            let released = DispatchTime.now().uptimeNanoseconds
            diagnostics.emit("renderer.finiteCommitWindow epoch=\(epoch) acquiredNs=\(acquired) committedNs=\(committed) releasedNs=\(released)")
            diagnostics.emit("renderer.finiteCommitTiming epoch=\(epoch) waitNs=\(acquired - beforeCommit) holdNs=\(committed - acquired)"
                + " rateNs=\(rateNs) enqueueNs=\(afterEnqueue - beforeEnqueue)"
                + " first=\(first ? 1 : 0) successor=\(successorFirst ? 1 : 0)")
        }
        // Synchronous observation of the actual submitted buffer, only
        // after releasing the cancellation lock. No acoustic claim.
        finiteCommitObserver?(buffer, epoch)
        if let firstEvent { diagnostics.emit(firstEvent) }
        if successorFirst { diagnostics.emit("renderer.finiteSuccessorFirstPCM epoch=\(epoch)") }
    }

    // Owner-queue snapshot after a command, not a heap or acoustic oracle.
    @MainActor
    func finiteOwnerReleasedForAcceptance() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning:
                    self.decoder == nil && self.finiteLifetime == nil
                    && self.finiteCancellation == nil && self.nextTrack == nil
                    && !self.requesting && !self.started && !self.wantsToPlay
                    && self.submittedSnapshot() == nil
                    && self.publicationSnapshot().stamp == nil)
            }
        }
    }

    func setFiniteCommitObserver(_ observer: (@Sendable (CMSampleBuffer, UInt64) -> Void)?) {
        queue.async { [weak self] in self?.finiteCommitObserver = observer }
    }

    func enqueueNext(_ track: ApoloTrack) {
        guard let lifetime = submittedSnapshot(), let reservation = lifetime.reserve() else { return }
        queue.async { [weak self] in
            guard let self, !self.isLive, self.finiteLifetime === lifetime,
                  lifetime.isPending(reservation) else { return }
            self.nextTrack = (track, reservation)
            self.finishToken &+= 1
            // The host may have already reached `.finished`; restart the
            // renderer so the queued track actually plays. Clearing `started`
            // makes the first new buffer re-arm the synchronizer rate.
            if !self.requesting {
                self.started = false
                self.startRequesting()
            }
        }
    }

    func clearNext() {
        submittedSnapshot()?.clearPending()
        queue.async { [weak self] in
            self?.nextTrack = nil
        }
    }

    /// Opens the next source on the running synchronizer and hands it the
    /// timeline position the previous track ended at. Returns false when the
    /// source cannot be opened.
    private func start(next track: ApoloTrack, reservation: FiniteReadCancellation) -> Bool {
        guard let lifetime = finiteLifetime, lifetime.isPending(reservation) else { return false }
        var promoted = false
        defer { if !promoted { lifetime.discard(reservation) } }
        do {
            let decoder = AudioDecoder()
            decoder.processingSettings = equalizer
            decoder.limiterEnabled = limiterEnabled
            decoder.trackGainDB = track.effectiveGainDB
            decoder.startOffsetSeconds = max(
                timelineEnd,
                synchronizer.currentTime().seconds
            )
            try decoder.open(
                url: track.url,
                httpHeaders: track.httpHeaders,
                diagnostics: diagnostics,
                finiteCancellation: reservation,
                sessionConfiguration: finiteConfiguration
            )
            guard lifetime.promote(reservation) else {
                decoder.close()
                return false
            }
            promoted = true
            self.decoder?.close()
            self.decoder = decoder
            self.finiteCancellation = reservation
            self.trackGainDB = track.effectiveGainDB
            self.setTrackStart(decoder.startOffsetSeconds)
            self.finishToken &+= 1
            let stamp = FinitePublicationStamp(lifetime: lifetime, token: reservation)
            self.setPublicationStamp(stamp)
            self.awaitingSuccessorPCM = true
            guard stamp.isCurrent else { return false }
            diagnostics.emit("renderer.finiteSuccessorCommitted epoch=\(currentPlaybackEpoch)")
            if stamp.isCurrent { onTrackChange(track, currentPlaybackEpoch, stamp) }
            return true
        } catch {
            return false
        }
    }

    private func reset() {
        let measured = finiteCancellation != nil
        let epoch = measured ? currentPlaybackEpoch : 0
        let hadDecoder = decoder != nil
        let begin = measured ? DispatchTime.now().uptimeNanoseconds : 0
        isLive = false
        requesting = false
        renderer.stopRequestingMediaData()
        renderer.flush()
        let flushed = measured ? DispatchTime.now().uptimeNanoseconds : 0
        synchronizer.setRate(0, time: .zero)
        decoder?.close()
        decoder = nil
        let closed = measured ? DispatchTime.now().uptimeNanoseconds : 0
        finiteCancellation = nil
        finiteLifetime = nil
        awaitingSuccessorPCM = false
        setPublicationStamp(nil)
        started = false
        wantsToPlay = false
        lastPCMRouteWasExternal = false
        awaitingManualRouteRecovery = false
        nextTrack = nil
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
