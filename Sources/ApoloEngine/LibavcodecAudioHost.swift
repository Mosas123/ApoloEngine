import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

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
    private let onState: @Sendable (PlaybackState, UInt64) -> Void
    private let onTime: @Sendable (TimeInterval, UInt64) -> Void
    private let onTrackChange: @Sendable (ApoloTrack, UInt64) -> Void
    private let diagnostics: AudioDiagnostics
    private let epochLock = NSLock()
    private var playbackEpoch: UInt64 = 0

    private var decoder: AudioDecoder?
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
    private var nextTrack: ApoloTrack?
    private var timelineEnd: TimeInterval = 0
#if DEBUG
    // Diagnostic only: exact end of the last enqueued PCM buffer, not a
    // hardware presentation acknowledgement. Never used to drive playback.
    private var g0LastPCMEnd: CMTime = .invalid
    private var g0LastPCMRate: Int32 = 0
    private var g0FiniteReadCancellation: (epoch: UInt64, token: G0FiniteCancellation)?

    // Opt-in laboratory only. The caller supplies a previously verified
    // local fixture. No provider discovery or public API is wired here.
    private struct G0QueuePlan: Sendable {
        let url: URL
        let epoch: UInt64
        let delay: TimeInterval
        let offHost: Bool
        let workerGate: DispatchSemaphore?
        let lifetime: G0LifetimeProbe?
    }

    // Weak-only laboratory observation. No ownership of decoder/source/parcel
    // escapes their executing queues; the lock guards the weak slots and masks.
    final class G0LifetimeProbe: @unchecked Sendable {
        private let lock = NSLock()
        private weak var original: AnyObject?
        private weak var worker: AnyObject?
        private weak var source: AnyObject?
        private weak var parcel: AnyObject?
        private var seen = 0

        func recordOriginal(_ value: AnyObject) {
            lock.lock()
            original = value
            seen |= 1
            lock.unlock()
        }
        func recordWorker(_ value: AnyObject) {
            lock.lock()
            worker = value
            seen |= 2
            lock.unlock()
        }
        func recordSource(_ value: AnyObject) {
            lock.lock()
            source = value
            seen |= 4
            lock.unlock()
        }
        func recordParcel(_ value: AnyObject) {
            lock.lock()
            parcel = value
            seen |= 8
            lock.unlock()
        }
        func snapshot() -> (seen: Int, alive: Int) {
            lock.lock()
            defer { lock.unlock() }
            let alive = (original == nil ? 0 : 1) | (worker == nil ? 0 : 2)
                | (source == nil ? 0 : 4) | (parcel == nil ? 0 : 8)
            return (seen, alive)
        }
    }

    // The worker owns its decoder until it publishes a single-use parcel.
    // Neither the old decoder nor renderer is ever accessed by the worker.
    private final class G0WorkerCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private final class G0PreparedHandoff: @unchecked Sendable {
        private let lock = NSLock()
        private var payload: (AudioDecoder, CMSampleBuffer)?
        init(decoder: AudioDecoder, first: CMSampleBuffer) {
            payload = (decoder, first)
        }
        func take() -> (AudioDecoder, CMSampleBuffer)? {
            lock.lock()
            defer { lock.unlock() }
            let result = payload
            payload = nil
            return result
        }
    }

    private let g0WorkerQueue = DispatchQueue(label: "com.apolo.engine.g0.prepare", qos: .userInitiated)
    private var g0WorkerBusy = false
    private var g0WorkerCancellation: G0WorkerCancellation?
    private var g0QueuePlan: G0QueuePlan?
    private var g0RecoverySerial: UInt64 = 0
    private var g0RecoveryPending = false
    private var g0EnqueueObserver: (@Sendable (CMSampleBuffer, UInt64) -> Void)?
#endif
    /// Absolute synchronizer position where the current track starts. The
    /// public time is always relative to it, even after gapless switches.
    private var trackStart: TimeInterval = 0
    private let timelineLock = NSLock()
    private var finishToken: UInt64 = 0

    init(
        onState: @escaping @Sendable (PlaybackState, UInt64) -> Void,
        onTime: @escaping @Sendable (TimeInterval, UInt64) -> Void,
        onTrackChange: @escaping @Sendable (ApoloTrack, UInt64) -> Void,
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
            let observedEpoch = self?.currentPlaybackEpoch
            self?.queue.async { [weak self] in
                guard let self else { return }
                let timestamp = seconds.map { String(format: "%.3f", $0) } ?? "unknown"
                self.diagnostics.emit(
                    "renderer.autoFlush epoch=\(self.currentPlaybackEpoch) "
                        + "flushAt=\(timestamp) "
                        + "started=\(self.started) wantsPlay=\(self.wantsToPlay)"
                )
                if let observedEpoch {
                    self.handleAutomaticFlush(observedEpoch: observedEpoch)
                }
            }
        }
        timeObserver = synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self, time.isNumeric else { return }
            self.onTime(
                max(0, time.seconds - self.currentTrackStart),
                self.currentPlaybackEpoch
            )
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
#if DEBUG
        if observedEpoch == currentPlaybackEpoch {
            g0InvalidateQueueHandoff(reason: "automaticFlush")
        }
#endif
        guard observedEpoch == currentPlaybackEpoch,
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
#if DEBUG
            g0LastPCMEnd = .invalid
            g0LastPCMRate = 0
#endif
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
        guard !isLive, let decoder,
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
            // Apple recommends an explicit flush on the enqueue queue after
            // an automatic flush to discard any stranded future samples.
            renderer.flush()
#if DEBUG
            g0LastPCMEnd = .invalid
            g0LastPCMRate = 0
#endif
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
            awaitingManualRouteRecovery = false
            diagnostics.emit(
                "renderer.routeRecovery failed reason=\(reason) "
                    + "epoch=\(currentPlaybackEpoch)"
            )
            publish(.failed("Audio output recovery failed"))
            return false
        }
    }

#if DEBUG
    // Explicit laboratory opt-in. The caller requests transport cancellation
    // off-queue before submitting Stop/replacement. The decoder is still
    // exclusively owned and torn down by this host queue.
    func g0ObserveFiniteCancellation(_ token: G0FiniteCancellation, epoch: UInt64) {
        queue.async { [weak self] in
            self?.g0FiniteReadCancellation = (epoch, token)
        }
    }

    private func g0SuppressCancelledFiniteRead() -> Bool {
        guard let intent = g0FiniteReadCancellation,
              intent.epoch == currentPlaybackEpoch,
              intent.token.isCancelled else { return false }
        requesting = false
        renderer.stopRequestingMediaData()
        diagnostics.emit("renderer.g0FiniteCancelled epoch=\(currentPlaybackEpoch)")
        // The caller's queued control owns reset/close. No error/EOF/PCM
        // is published for this cancelled read.
        return true
    }

    func g0ArmQueueHandoff(
        url: URL, epoch: UInt64, delay: TimeInterval,
        offHost: Bool = false, workerGate: DispatchSemaphore? = nil,
        lifetime: G0LifetimeProbe? = nil,
        observeEnqueue: @escaping @Sendable (CMSampleBuffer, UInt64) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.g0QueuePlan = G0QueuePlan(url: url, epoch: epoch, delay: delay,
                                          offHost: offHost, workerGate: workerGate, lifetime: lifetime)
            self.g0EnqueueObserver = observeEnqueue
        }
    }

    // Diagnostic timestamps are captured on the executing queue. The caller's
    // submit timestamp is passed by value; no host state is read off-queue.
    private func g0Trace(_ event: String, detail: String = "") {
        guard g0EnqueueObserver != nil else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        diagnostics.emit("renderer.g0Timeline event=\(event) ns=\(now) epoch=\(currentPlaybackEpoch) serial=\(g0RecoverySerial) pending=\(g0RecoveryPending ? 1 : 0) \(detail)")
    }

    private func g0InvalidateQueueHandoff(reason: String) {
        g0Trace("invalidate.entry", detail: "reason=\(reason)")
        g0RecoverySerial &+= 1
        g0WorkerCancellation?.cancel()
        g0WorkerCancellation = nil
        if g0RecoveryPending {
            g0RecoveryPending = false
            synchronizer.setRate(0, time: synchronizer.currentTime())
            diagnostics.emit("renderer.g0HandoffCancelled epoch=\(currentPlaybackEpoch) reason=\(reason)")
        }
        g0Trace("invalidate.return", detail: "reason=\(reason)")
    }

    // Leave the current timebase and already submitted PCM alone during
    // this experiment. Do not use a clock estimate as a sample receipt.
    // Work is serialized with the host; only the deliberate delay yields
    // to queued commands. Bounded replay is not interruptible once begun.
    private func g0TryQueueHandoff(error: Error) -> Bool {
        guard let plan = g0QueuePlan else { return false }
        g0QueuePlan = nil
        guard let apolo = error as? ApoloError, case .readFailed(let code) = apolo, code == -5,
              plan.url.isFileURL, plan.epoch == currentPlaybackEpoch,
              plan.delay.isFinite, plan.delay >= 0, plan.delay <= 2,
              !isLive, started, wantsToPlay, !awaitingManualRouteRecovery,
              nextTrack == nil, currentTrackStart == 0,
              equalizer == .flat, !limiterEnabled, trackGainDB == 0,
              g0LastPCMEnd.isNumeric, g0LastPCMRate > 0 else { return false }
        let end = g0LastPCMEnd
        let rate = g0LastPCMRate
        let boundary = CMTimeConvertScale(end, timescale: rate, method: .roundTowardZero)
        let clock = synchronizer.currentTime()
        guard boundary.isNumeric, CMTimeCompare(boundary, end) == 0,
              boundary.value > 0, boundary.value <= 1_048_576,
              clock.isNumeric, CMTimeCompare(clock, .zero) >= 0,
              CMTimeCompare(clock, end) < 0, synchronizer.rate > 0 else { return false }
        guard !plan.offHost || !g0WorkerBusy else { return false }
        g0RecoverySerial &+= 1
        let serial = g0RecoverySerial
        g0RecoveryPending = true
        let entry = DispatchTime.now().uptimeNanoseconds
        g0Trace("pending", detail: "offHost=\(plan.offHost ? 1 : 0) ahead=\(end.seconds - clock.seconds)")
        diagnostics.emit("renderer.g0HandoffPending epoch=\(plan.epoch) endFrame=\(boundary.value) rate=\(rate) clock=\(clock.seconds) ahead=\(end.seconds - clock.seconds)")
        if plan.offHost {
            if let decoder { plan.lifetime?.recordOriginal(decoder) }
            g0StartWorkerHandoff(plan: plan, serial: serial, end: end, rate: rate,
                                 boundary: boundary.value, entry: entry,
                                 budget: min(2, end.seconds - clock.seconds))
            return true
        }
        let scheduled = DispatchTime.now() + plan.delay
        g0Trace("legacy.scheduled", detail: "dueNs=\(scheduled.uptimeNanoseconds) planSerial=\(serial)")
        queue.asyncAfter(deadline: scheduled) { [weak self] in
            guard let self else { return }
            self.g0Trace("legacy.entry", detail: "dueNs=\(scheduled.uptimeNanoseconds) planSerial=\(serial) planEpoch=\(plan.epoch)")
            guard self.g0RecoveryPending, self.g0RecoverySerial == serial,
                  self.currentPlaybackEpoch == plan.epoch else {
                self.diagnostics.emit("renderer.g0HandoffStale epoch=\(plan.epoch) currentEpoch=\(self.currentPlaybackEpoch)")
                return
            }
            self.g0RecoveryPending = false
            let fresh = AudioDecoder()
            fresh.processingSettings = self.equalizer
            fresh.limiterEnabled = self.limiterEnabled
            fresh.trackGainDB = self.trackGainDB
            var adopted = false
            defer { if !adopted { fresh.close() } }
            do {
                guard self.wantsToPlay, self.started, !self.awaitingManualRouteRecovery,
                      CMTimeCompare(self.g0LastPCMEnd, end) == 0,
                      self.synchronizer.rate > 0,
                      CMTimeCompare(self.synchronizer.currentTime(), end) < 0 else {
                    throw ApoloError.playbackUnavailable
                }
                let source = try OpenedSource.open(url: plan.url)
                defer { source.close() }
                guard source.info.audioTracks.first?.sampleRate == Int(rate),
                      source.info.audioTracks.first?.channels == 2,
                      source.info.audioTracks.first?.codec == "flac" else {
                    throw ApoloError.playbackUnavailable
                }
                try fresh.adopt(source)
                var first: CMSampleBuffer?
                var replayed: Int64 = 0
                for _ in 0..<1024 {
                    guard self.synchronizer.currentTime().seconds < end.seconds,
                          let buffer = try fresh.readNextBuffer() else {
                        throw ApoloError.playbackUnavailable
                    }
                    let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                    let frames = Int64(CMSampleBufferGetNumSamples(buffer))
                    guard frames > 0,
                          CMTimeCompare(pts, CMTime(value: replayed, timescale: rate)) == 0 else {
                        throw ApoloError.playbackUnavailable
                    }
                    if replayed == boundary.value {
                        first = buffer
                        break
                    }
                    replayed += frames
                    guard replayed <= boundary.value else { throw ApoloError.playbackUnavailable }
                }
                guard let first, replayed == boundary.value,
                      self.g0RecoverySerial == serial,
                      self.currentPlaybackEpoch == plan.epoch,
                      self.synchronizer.rate > 0 else { throw ApoloError.playbackUnavailable }
                let beforeSwap = self.synchronizer.currentTime()
                guard beforeSwap.isNumeric, CMTimeCompare(beforeSwap, end) < 0,
                      self.renderer.isReadyForMoreMediaData else {
                    throw ApoloError.playbackUnavailable
                }
                // Both decoders have only been touched on this serial queue.
                // Preserve renderer, started, clock, trackStart and timeline.
                self.decoder?.close()
                self.decoder = fresh
                adopted = true
                self.finishToken &+= 1
                self.enqueueDecoded(first)
                let afterEnqueue = self.synchronizer.currentTime()
                self.diagnostics.emit("renderer.g0HandoffAccepted epoch=\(plan.epoch) boundary=\(boundary.value) replayed=\(replayed) clock=\(beforeSwap.seconds) ahead=\(end.seconds - beforeSwap.seconds) afterEnqueue=\(afterEnqueue.seconds) remainingAtEnqueue=\(end.seconds - afterEnqueue.seconds) elapsedMs=\(AudioDiagnostics.elapsedMs(since: entry))")
                self.startRequesting()
            } catch {
                self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
                self.g0Trace("legacy.rejected", detail: "planSerial=\(serial) clock=\(self.synchronizer.currentTime().seconds) end=\(end.seconds)")
                self.diagnostics.emit("renderer.g0HandoffRejected epoch=\(plan.epoch) clock=\(self.synchronizer.currentTime().seconds)")
                self.publish(.failed(Self.describe(error)))
            }
        }
        return true
    }

    // DEBUG, local pre-verified FLAC only. The wall budget is conservative:
    // the old media clock still determines whether an enqueue is admissible.
    private func g0StartWorkerHandoff(
        plan: G0QueuePlan, serial: UInt64, end: CMTime, rate: Int32,
        boundary: Int64, entry: UInt64, budget: TimeInterval
    ) {
        let cancellation = G0WorkerCancellation()
        g0WorkerCancellation = cancellation
        g0WorkerBusy = true
        let deadline = DispatchTime.now() + budget
        let hostQueue = queue
        let workerQueue = g0WorkerQueue
        // Deadline handling never waits for the worker to return.
        g0Trace("deadline.scheduled", detail: "dueNs=\(deadline.uptimeNanoseconds) planSerial=\(serial)")
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.g0Trace("deadline.entry", detail: "dueNs=\(deadline.uptimeNanoseconds) planSerial=\(serial) planEpoch=\(plan.epoch)")
            guard self.g0RecoveryPending, self.g0RecoverySerial == serial,
                  self.currentPlaybackEpoch == plan.epoch else { return }
            cancellation.cancel()
            self.g0WorkerCancellation = nil
            self.g0RecoveryPending = false
            self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
            self.g0Trace("deadline.fired", detail: "planSerial=\(serial)")
            self.diagnostics.emit("renderer.g0WorkerDeadline epoch=\(plan.epoch)")
            self.publish(.failed("Recovery preparation deadline"))
        }
        let atGate: @Sendable () -> Void = { [weak self] in
            let decodedNs = DispatchTime.now().uptimeNanoseconds
            hostQueue.async { [weak self] in
                self?.g0Trace("gate.delivered", detail: "decodedNs=\(decodedNs) planSerial=\(serial)")
                self?.diagnostics.emit("renderer.g0WorkerGate epoch=\(plan.epoch) decoded=1")
            }
        }
        let workerDiagnostics = diagnostics
        let workerTrace: @Sendable (String) -> Void = { event in
            let now = DispatchTime.now().uptimeNanoseconds
            workerDiagnostics.emit("renderer.g0WorkerLifecycle event=\(event) ns=\(now) epoch=\(plan.epoch) serial=\(serial)")
        }
        let workerScheduled = DispatchTime.now() + plan.delay
        g0Trace("worker.scheduled", detail: "dueNs=\(workerScheduled.uptimeNanoseconds) planSerial=\(serial)")
        workerQueue.asyncAfter(deadline: workerScheduled) { [weak self] in
            workerTrace("worker.entry")
            let prepared = Self.g0PrepareWorker(
                plan: plan, rate: rate, boundary: boundary,
                deadline: deadline, cancellation: cancellation, atGate: atGate,
                trace: workerTrace
            )
            // Publication is the only ownership crossing. No subsequent
            // worker access to this decoder/PCM, even on a stale completion.
            let returnedNs = DispatchTime.now().uptimeNanoseconds
            hostQueue.async { [weak self] in
                guard let self else { return }
                self.g0Trace("worker.delivered", detail: "returnedNs=\(returnedNs) planSerial=\(serial) prepared=\(prepared == nil ? 0 : 1)")
                self.g0WorkerBusy = false
                guard self.g0RecoveryPending, self.g0RecoverySerial == serial,
                      self.currentPlaybackEpoch == plan.epoch else {
                    // Dispose of an unadopted decoder without touching the renderer.
                    // If the host has gone away, ARC disposes the parcel instead.
                    if let (unused, _) = prepared?.take() { unused.close() }
                    self.diagnostics.emit("renderer.g0HandoffStale epoch=\(plan.epoch) currentEpoch=\(self.currentPlaybackEpoch)")
                    return
                }
                self.g0RecoveryPending = false
                self.g0WorkerCancellation = nil
                let before = self.synchronizer.currentTime()
                guard !cancellation.isCancelled, DispatchTime.now() < deadline,
                      self.wantsToPlay, self.started, !self.awaitingManualRouteRecovery,
                      self.nextTrack == nil, self.currentTrackStart == 0,
                      self.equalizer == .flat, !self.limiterEnabled, self.trackGainDB == 0,
                      CMTimeCompare(self.g0LastPCMEnd, end) == 0,
                      self.synchronizer.rate > 0, before.isNumeric,
                      CMTimeCompare(before, end) < 0, self.renderer.isReadyForMoreMediaData,
                      let (fresh, first) = prepared?.take() else {
                    if let (unused, _) = prepared?.take() { unused.close() }
                    self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
                    self.diagnostics.emit("renderer.g0HandoffRejected epoch=\(plan.epoch) worker=1")
                    self.publish(.failed("Recovery preparation unavailable"))
                    return
                }
                // The original decoder was never used on the worker.
                self.g0Trace("swap.old.close.begin")
                self.decoder?.close()
                self.g0Trace("swap.old.close.return")
                // Closing can consume margin. Recheck immediately before enqueue.
                let beforeEnqueue = self.synchronizer.currentTime()
                guard DispatchTime.now() < deadline, beforeEnqueue.isNumeric,
                      CMTimeCompare(beforeEnqueue, end) < 0,
                      self.renderer.isReadyForMoreMediaData else {
                    fresh.close()
                    self.decoder = nil
                    self.synchronizer.setRate(0, time: beforeEnqueue.isNumeric ? beforeEnqueue : .zero)
                    self.diagnostics.emit("renderer.g0HandoffRejected epoch=\(plan.epoch) worker=1 afterClose=1")
                    self.publish(.failed("Recovery margin exhausted"))
                    return
                }
                self.decoder = fresh
                self.finishToken &+= 1
                self.g0Trace("swap.enqueue.begin")
                self.enqueueDecoded(first)
                self.g0Trace("swap.enqueue.return")
                let after = self.synchronizer.currentTime()
                self.diagnostics.emit("renderer.g0HandoffAccepted epoch=\(plan.epoch) boundary=\(boundary) replayed=\(boundary) clock=\(beforeEnqueue.seconds) ahead=\(end.seconds - beforeEnqueue.seconds) afterEnqueue=\(after.seconds) remainingAtEnqueue=\(end.seconds - after.seconds) elapsedMs=\(AudioDiagnostics.elapsedMs(since: entry)) worker=1")
                self.startRequesting()
            }
        }
    }

    private static func g0PrepareWorker(
        plan: G0QueuePlan, rate: Int32, boundary: Int64,
        deadline: DispatchTime, cancellation: G0WorkerCancellation,
        atGate: @Sendable () -> Void,
        trace: @Sendable (String) -> Void
    ) -> G0PreparedHandoff? {
        func allowed() -> Bool {
            !cancellation.isCancelled && DispatchTime.now() < deadline
        }
        guard allowed(), plan.url.isFileURL else { return nil }
        let fresh = AudioDecoder()
        trace("decoder.created")
        plan.lifetime?.recordWorker(fresh)
        fresh.processingSettings = .flat
        fresh.limiterEnabled = false
        fresh.trackGainDB = 0
        var transferred = false
        defer {
            if !transferred {
                trace("decoder.close.begin")
                fresh.close()
                trace("decoder.close.return")
            }
        }
        do {
            trace("open.begin")
            let source = try OpenedSource.open(url: plan.url)
            trace("open.return")
            plan.lifetime?.recordSource(source)
            defer {
                trace("source.close.begin")
                source.close()
                trace("source.close.return")
            }
            guard allowed(), source.info.audioTracks.first?.sampleRate == Int(rate),
                  source.info.audioTracks.first?.channels == 2,
                  source.info.audioTracks.first?.codec == "flac" else { return nil }
            trace("adopt.begin")
            try fresh.adopt(source)
            trace("adopt.return")
            var replayed: Int64 = 0
            trace("replay.begin")
            for index in 0..<1024 {
                guard allowed(), let buffer = try fresh.readNextBuffer(), allowed() else { return nil }
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                let frames = Int64(CMSampleBufferGetNumSamples(buffer))
                guard frames > 0,
                      CMTimeCompare(pts, CMTime(value: replayed, timescale: rate)) == 0 else { return nil }
                if index == 0 { trace("replay.first") }
                // Test gate only, after actual decoding and before publication.
                if index == 0, let gate = plan.workerGate {
                    atGate()
                    let gateDeadline = DispatchTime.now() + 3
                    trace("gate.wait.begin")
                    let gateResult = gate.wait(timeout: gateDeadline)
                    trace(gateResult == .success ? "gate.wait.signaled" : "gate.wait.timedOut")
                    guard gateResult == .success else { return nil }
                    let mayContinue = allowed()
                    trace(mayContinue ? "gate.allowed" : "gate.cancelledOrExpired")
                    guard mayContinue else { return nil }
                }
                if replayed == boundary {
                    trace("replay.boundary")
                    let parcel = G0PreparedHandoff(decoder: fresh, first: buffer)
                    plan.lifetime?.recordParcel(parcel)
                    transferred = true
                    trace("decoder.transfer")
                    return parcel
                }
                replayed += frames
                guard replayed <= boundary else { return nil }
            }
        } catch { return nil }
        return nil
    }
#endif

    private var currentPlaybackEpoch: UInt64 {
        epochLock.lock()
        defer { epochLock.unlock() }
        return playbackEpoch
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

    func load(url: URL, httpHeaders: [String: String], epoch: UInt64 = 0) {
        queue.async { [weak self] in
            guard let self else { return }
            self.setPlaybackEpoch(epoch)
            self.reset()
            do {
                let decoder = AudioDecoder()
                decoder.processingSettings = self.equalizer
                decoder.limiterEnabled = self.limiterEnabled
                decoder.trackGainDB = self.trackGainDB
                try decoder.open(
                    url: url, httpHeaders: httpHeaders, diagnostics: self.diagnostics
                )
                self.decoder = decoder
                self.wantsToPlay = true
                self.publish(.loading)
                self.startRequesting()
            } catch {
                self.publish(.failed(Self.describe(error)))
            }
        }
    }

    /// Adopts a source the engine already opened and probed.
    func load(
        source: OpenedSource,
        isLive: Bool = false,
        epoch: UInt64 = 0
    ) {
#if DEBUG
        let submittedNs = DispatchTime.now().uptimeNanoseconds
#endif
        queue.async { [weak self] in
            guard let self else { return }
#if DEBUG
            self.g0Trace("load.entry", detail: "submittedNs=\(submittedNs) targetEpoch=\(epoch)")
#endif
            self.setPlaybackEpoch(epoch)
            self.reset()
            self.isLive = isLive
            do {
                let decoder = AudioDecoder()
                decoder.processingSettings = self.equalizer
                decoder.limiterEnabled = self.limiterEnabled
                decoder.trackGainDB = self.trackGainDB
                try decoder.adopt(source)
                self.decoder = decoder
                self.wantsToPlay = true
                self.publish(.loading)
                self.startRequesting()
            } catch {
                self.publish(.failed(Self.describe(error)))
            }
        }
    }

    func play() {
        queue.async { [weak self] in
            guard let self else { return }
#if DEBUG
            self.g0InvalidateQueueHandoff(reason: "play")
#endif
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
#if DEBUG
        let submittedNs = DispatchTime.now().uptimeNanoseconds
#endif
        queue.async { [weak self] in
            guard let self else { return }
#if DEBUG
            self.g0Trace("pause.entry", detail: "submittedNs=\(submittedNs)")
            self.g0InvalidateQueueHandoff(reason: "pause")
#endif
            self.wantsToPlay = false
            if self.started {
                self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
            }
            self.publish(.paused)
        }
    }

    func seek(to seconds: TimeInterval) {
        queue.async { [weak self] in
            guard let self, let decoder = self.decoder else { return }
#if DEBUG
            self.g0InvalidateQueueHandoff(reason: "seek")
#endif
            do {
                let relativeTarget = max(0, seconds)
                let target = self.currentTrackStart + relativeTarget
                try decoder.seek(to: relativeTarget)
                self.awaitingManualRouteRecovery = false
                // Never run the synchronizer across an empty flushed renderer:
                // the old code resumed rate=1 here, before the first new PCM.
                // First PCM now re-arms playback with the preroll gate.
                self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
                self.renderer.flush()
#if DEBUG
                self.g0LastPCMEnd = .invalid
                self.g0LastPCMRate = 0
#endif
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
                self.publish(.failed("Seek failed"))
            }
        }
    }

    func stop() {
#if DEBUG
        let submittedNs = DispatchTime.now().uptimeNanoseconds
#endif
        queue.async { [weak self] in
            guard let self else { return }
#if DEBUG
            self.g0Trace("stop.entry", detail: "submittedNs=\(submittedNs)")
#endif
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
#if DEBUG
            self.g0InvalidateQueueHandoff(reason: "configure")
#endif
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
        guard !requesting, decoder != nil else { return }
        requesting = true
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            self?.provideMoreMedia()
        }
    }

    private func provideMoreMedia() {
        // One buffer per callback. The renderer calls this again as soon as
        // it wants more, so control commands queued on this serial queue
        // (pause, seek, load) run between refill steps instead of waiting for
        // a long burst to finish.
        guard renderer.isReadyForMoreMediaData else { return }
        guard let decoder else {
            requesting = false
            return
        }

#if DEBUG
        if g0SuppressCancelledFiniteRead() { return }
#endif
        let buffer: CMSampleBuffer?
        let readStarted = DispatchTime.now().uptimeNanoseconds
        let beforeClock = synchronizer.currentTime().seconds
        let beforeAhead = max(0, timelineEnd - beforeClock)
        do {
            buffer = try decoder.readNextBuffer()
        } catch {
#if DEBUG
            if g0SuppressCancelledFiniteRead() { return }
#endif
            diagnostics.record(
                .decoderRead,
                milliseconds: AudioDiagnostics.elapsedMs(since: readStarted)
            )
            diagnostics.emit(
                "renderer.decodeFailure epoch=\(currentPlaybackEpoch) "
                    + "readMs=\(AudioDiagnostics.elapsedMs(since: readStarted)) "
                    + "clock=\(String(format: "%.3f", beforeClock)) "
                    + "ahead=\(String(format: "%.3f", beforeAhead))"
            )
            requesting = false
            renderer.stopRequestingMediaData()
#if DEBUG
            if g0TryQueueHandoff(error: error) { return }
#endif
            let freezeTime = synchronizer.currentTime()
            synchronizer.setRate(0, time: freezeTime)
#if DEBUG
            if !isLive {
                let observed = synchronizer.currentTime()
                diagnostics.emit(
                    "renderer.failureFrontier epoch=\(currentPlaybackEpoch) "
                        + "freezeValue=\(freezeTime.value) freezeScale=\(freezeTime.timescale) "
                        + "freezeEpoch=\(freezeTime.epoch) freezeNumeric=\(freezeTime.isNumeric ? 1 : 0) "
                        + "observedValue=\(observed.value) observedScale=\(observed.timescale) "
                        + "observedEpoch=\(observed.epoch) observedNumeric=\(observed.isNumeric ? 1 : 0) "
                        + "endValue=\(g0LastPCMEnd.value) endScale=\(g0LastPCMEnd.timescale) "
                        + "endEpoch=\(g0LastPCMEnd.epoch) endNumeric=\(g0LastPCMEnd.isNumeric ? 1 : 0) "
                        + "sampleRate=\(g0LastPCMRate) trackStart=\(currentTrackStart) "
                        + "started=\(started ? 1 : 0) wantsPlay=\(wantsToPlay ? 1 : 0)"
                )
            }
#endif
            publish(.failed(Self.describe(error)))
            return
        }

#if DEBUG
        if g0SuppressCancelledFiniteRead() { return }
#endif
        let readMs = AudioDiagnostics.elapsedMs(since: readStarted)
        diagnostics.record(.decoderRead, milliseconds: readMs)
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

        if let next = nextTrack, start(next: next) {
            nextTrack = nil
            if let newDecoder = self.decoder,
               let first = try? newDecoder.readNextBuffer() {
                enqueueDecoded(first)
            }
            return
        }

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
        diagnostics.emit(
            "renderer.finishScheduled epoch=\(currentPlaybackEpoch) "
                + "remaining=\(String(format: "%.3f", remaining)) token=\(token)"
        )
        queue.asyncAfter(deadline: .now() + remaining + 0.3) { [weak self] in
            guard let self, self.finishToken == token else { return }
            self.diagnostics.emit(
                "renderer.finishFired epoch=\(self.currentPlaybackEpoch) "
                    + "clock=\(String(format: "%.3f", self.synchronizer.currentTime().seconds)) "
                    + "timelineEnd=\(String(format: "%.3f", self.timelineEnd)) "
                    + "ahead=\(String(format: "%.3f", max(0, self.timelineEnd - self.synchronizer.currentTime().seconds))) "
                    + "wantsPlay=\(self.wantsToPlay)"
            )
            self.synchronizer.setRate(0, time: self.synchronizer.currentTime())
            self.publish(.finished)
        }
    }

    private func enqueueDecoded(_ buffer: CMSampleBuffer) {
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
#if DEBUG
        g0EnqueueObserver?(buffer, currentPlaybackEpoch)
        g0LastPCMEnd = .invalid
        g0LastPCMRate = 0
        if let format = CMSampleBufferGetFormatDescription(buffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format),
           asbd.pointee.mFormatID == kAudioFormatLinearPCM {
            let rate = asbd.pointee.mSampleRate
            let start = CMSampleBufferGetPresentationTimeStamp(buffer)
            if rate.isFinite, rate > 0, rate <= Double(Int32.max),
               rate.rounded(.towardZero) == rate, start.isNumeric {
                g0LastPCMRate = Int32(rate)
                g0LastPCMEnd = CMTimeAdd(start, CMTime(
                    value: Int64(CMSampleBufferGetNumSamples(buffer)),
                    timescale: g0LastPCMRate
                ))
            }
        }
#endif
    }

    func enqueueNext(_ track: ApoloTrack) {
        queue.async { [weak self] in
            guard let self, !self.isLive else { return }
#if DEBUG
            self.g0InvalidateQueueHandoff(reason: "next")
#endif
            self.nextTrack = track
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
        queue.async { [weak self] in
#if DEBUG
            self?.g0InvalidateQueueHandoff(reason: "clearNext")
#endif
            self?.nextTrack = nil
        }
    }

    /// Opens the next source on the running synchronizer and hands it the
    /// timeline position the previous track ended at. Returns false when the
    /// source cannot be opened.
    private func start(next track: ApoloTrack) -> Bool {
        do {
            let decoder = AudioDecoder()
            decoder.processingSettings = equalizer
            decoder.limiterEnabled = limiterEnabled
            decoder.trackGainDB = track.effectiveGainDB
            self.trackGainDB = track.effectiveGainDB
            decoder.startOffsetSeconds = max(
                timelineEnd,
                synchronizer.currentTime().seconds
            )
            try decoder.open(
                url: track.url,
                httpHeaders: track.httpHeaders,
                diagnostics: diagnostics
            )
            self.decoder?.close()
            self.decoder = decoder
            self.setTrackStart(decoder.startOffsetSeconds)
            self.finishToken &+= 1
            onTrackChange(track, currentPlaybackEpoch)
            return true
        } catch {
            return false
        }
    }

    private func reset() {
#if DEBUG
        g0Trace("reset.entry")
        g0InvalidateQueueHandoff(reason: "reset")
#endif
        isLive = false
        requesting = false
        renderer.stopRequestingMediaData()
        renderer.flush()
        synchronizer.setRate(0, time: .zero)
#if DEBUG
        if decoder != nil { g0Trace("reset.decoder.close.begin") }
#endif
        decoder?.close()
#if DEBUG
        if decoder != nil { g0Trace("reset.decoder.close.return") }
#endif
        decoder = nil
        started = false
        wantsToPlay = false
        lastPCMRouteWasExternal = false
        awaitingManualRouteRecovery = false
        nextTrack = nil
        timelineEnd = 0
#if DEBUG
        g0LastPCMEnd = .invalid
        g0LastPCMRate = 0
#endif
        setTrackStart(0)
        finishToken &+= 1
#if DEBUG
        g0Trace("reset.return")
#endif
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
#if DEBUG
        g0Trace("publish", detail: "state=\(String(describing: state))")
#endif
        onState(state, currentPlaybackEpoch)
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
