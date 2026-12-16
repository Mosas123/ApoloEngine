import AVFoundation
import CoreMedia
import Foundation

/// R6.1d-2a: HostAudioOutput adapter for the AVAudioEngine PCM backend. It is
/// not selected by LibavcodecAudioHost yet; the feature flag remains off.
final class PCMHostAudioOutput: HostAudioOutput, @unchecked Sendable {
    let format: PCMTransitionFormat
    private let renderer: AVAudioEnginePCMRenderer
    private let output: PCMTransitionOutput
    private let boundaryBuffer: PCMTransitionBoundaryBuffer
    private var pendingTail: [Float]?
    private var pendingPolicy: BoundaryPolicy?
    private let lock = NSLock()
    private var requestBlock: (() -> Void)?
    private var requestQueue: DispatchQueue?
    private var timeObservers: [UUID: DispatchSourceTimer] = [:]
    private var volumeValue: Float = 1
    private var fallback: AVSampleBufferHostOutput?
    private var flushHandler: (@Sendable (Double?) -> Void)?
    private var fallbackFlushObserver: NSObjectProtocol?
    private let boundarySink: BoundaryRecordSink
    private var pendingDecision: PCMBoundaryDecision?
    private var scheduledFrames: Int64 = 0

    init(
        format: PCMTransitionFormat = .stereo48k,
        boundarySink: BoundaryRecordSink = InertBoundaryRecordSink()
    ) {
        self.format = format
        self.renderer = AVAudioEnginePCMRenderer(format: format)
        self.output = PCMTransitionOutput(format: format, renderer: renderer)
        self.boundaryBuffer = PCMTransitionBoundaryBuffer(format: format)
        self.boundarySink = boundarySink
    }

    var isReadyForMoreMediaData: Bool {
        if let fallback { return fallback.isReadyForMoreMediaData }
        return renderer.canAccept
    }

    var volume: Float {
        get { lock.lock(); defer { lock.unlock() }; return volumeValue }
        set {
            lock.lock()
            volumeValue = newValue
            let activeFallback = fallback
            lock.unlock()
            renderer.volume = newValue
            activeFallback?.volume = newValue
        }
    }

    var rate: Float {
        if let fallback { return fallback.rate }
        return renderer.isPlaying ? 1 : 0
    }

    var delaysRateChangeUntilHasSufficientMediaData: Bool {
        get { fallback?.delaysRateChangeUntilHasSufficientMediaData ?? false }
        set {
            let activeFallback = fallback
            activeFallback?.delaysRateChangeUntilHasSufficientMediaData = newValue
        }
    }

    private func bufferMatchesFormat(_ buffer: CMSampleBuffer) -> Bool {
        guard let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else { return false }
        return Int(asbd.mSampleRate) == format.sampleRate
            && Int(asbd.mChannelsPerFrame) == format.channels
    }

    private func ensureFallback() -> AVSampleBufferHostOutput {
        lock.lock()
        if let fallback {
            lock.unlock()
            return fallback
        }
        let created = AVSampleBufferHostOutput()
        created.volume = volumeValue
        let handler = flushHandler
        fallback = created
        lock.unlock()
        if let handler {
            let observer = created.observeAutomaticFlushes(handler)
            lock.lock()
            fallbackFlushObserver = observer
            lock.unlock()
        }
        return created
    }

    func enqueue(_ buffer: CMSampleBuffer) {
        guard bufferMatchesFormat(buffer),
              let samples = PCMTransitionSampleBridge.extractSamples(from: buffer) else {
            // R6.2 safe fallback: a format outside the currently supported
            // PCM profile goes back to AVSampleBuffer instead of silently
            // dropping audio.
            ensureFallback().enqueue(buffer)
            requestNextIfNeeded()
            return
        }
        if let tail = pendingTail {
            pendingTail = nil
            let decision = pendingDecision
            let policy = pendingPolicy ?? .albumExact
            pendingPolicy = nil
            pendingDecision = nil
            if let decision {
                emitBoundary(decision: decision, tailSamples: tail.count)
            }
            let headCount = min(tail.count, samples.count)
            let head = Array(samples.prefix(headCount))
            let rest = Array(samples.dropFirst(headCount))
            if let applied = boundaryBuffer.apply(
                tail: tail,
                incomingHead: head,
                policy: policy
            ) {
                enqueuePCM(applied.outgoingTail)
                let combined = applied.incomingHead + rest
                let safe = combined.withUnsafeBufferPointer {
                    boundaryBuffer.pushOutgoing($0)
                }
                enqueuePCM(safe)
            } else {
                enqueuePCM(tail)
                let safe = boundaryBuffer.pushOutgoing(samples.withUnsafeBufferPointer { $0 })
                enqueuePCM(safe)
            }
        } else {
            let safe = boundaryBuffer.pushOutgoing(samples.withUnsafeBufferPointer { $0 })
            enqueuePCM(safe)
        }
        requestNextIfNeeded()
    }

    private func enqueuePCM(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        _ = output.accept(samples: samples)
        scheduledFrames += Int64(samples.count / format.channels)
    }

    private func emitBoundary(decision: PCMBoundaryDecision, tailSamples: Int) {
        let outgoingEnd = scheduledFrames + Int64(tailSamples / format.channels)
        let incomingStart = outgoingEnd
            + Int64(decision.gapSamples) - Int64(decision.overlapSamples)
        var flags: BoundaryFlags = []
        if decision.reloadRequired { flags.insert(.reloadRequired) }
        if decision.policy == .emergencyMicrofade { flags.insert(.truePeakRequired) }
        let record = BoundaryRecord(
            epoch: 0,
            queueEntryID: 0,
            outgoingID: 0,
            incomingID: 0,
            outgoingEndSample: outgoingEnd,
            incomingStartSample: incomingStart,
            policy: decision.policy,
            fallback: decision.fallback,
            outgoingRate: UInt32(format.sampleRate),
            incomingRate: UInt32(format.sampleRate),
            outgoingChannels: UInt8(format.channels),
            incomingChannels: UInt8(format.channels),
            flags: flags
        )
        boundarySink.record(record)
    }

    /// Called by the host immediately before the first buffer of a prepared
    /// successor is enqueued. The held outgoing tail is applied with the
    /// planner policy when that first buffer arrives.
    func prepareBoundary(_ decision: PCMBoundaryDecision) {
        guard fallback == nil else { return }
        let tail = boundaryBuffer.takeTail()
        guard !tail.isEmpty else { return }
        pendingTail = tail
        pendingPolicy = decision.policy
        pendingDecision = decision
    }

    /// Flushes an unpaired outgoing tail at normal EOF (no successor).
    func finishOutgoing() {
        if let tail = pendingTail {
            pendingTail = nil
            pendingPolicy = nil
            enqueuePCM(tail)
        }
        let tail = boundaryBuffer.takeTail()
        enqueuePCM(tail)
    }

    func flush() {
        if let fallback {
            fallback.flush()
            return
        }
        boundaryBuffer.clear()
        pendingTail = nil
        pendingPolicy = nil
        pendingDecision = nil
        output.flush()
        renderer.stop()
    }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping () -> Void) {
        let activeFallback: AVSampleBufferHostOutput? = {
            lock.lock(); defer { lock.unlock() }; return fallback
        }()
        if let activeFallback {
            activeFallback.requestMediaDataWhenReady(on: queue, using: block)
            return
        }
        lock.lock()
        requestBlock = block
        requestQueue = queue
        lock.unlock()
        queue.async { block() }
    }

    func stopRequestingMediaData() {
        lock.lock()
        requestBlock = nil
        requestQueue = nil
        let activeFallback = fallback
        lock.unlock()
        activeFallback?.stopRequestingMediaData()
    }

    private func requestNextIfNeeded() {
        lock.lock()
        let block = requestBlock
        let queue = requestQueue
        lock.unlock()
        if let block, let queue {
            queue.async { block() }
        }
    }

    func currentTime() -> CMTime {
        if let fallback { return fallback.currentTime() }
        return CMTime(seconds: renderer.currentTimeSeconds(), preferredTimescale: 600)
    }

    func setRate(_ rate: Float, time: CMTime) {
        if let fallback {
            fallback.setRate(rate, time: time)
            return
        }
        if rate > 0 {
            renderer.play()
        } else {
            renderer.pause()
        }
    }

    func addPeriodicTimeObserver(
        forInterval interval: CMTime,
        queue: DispatchQueue?,
        using block: @escaping @Sendable (CMTime) -> Void
    ) -> Any {
        let token = UUID()
        let timer = DispatchSource.makeTimerSource(queue: queue ?? .main)
        let milliseconds = max(10, Int(interval.seconds * 1000))
        timer.schedule(deadline: .now(), repeating: .milliseconds(milliseconds))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            block(self.currentTime())
        }
        lock.lock()
        timeObservers[token] = timer
        lock.unlock()
        timer.resume()
        return token
    }

    func removeTimeObserver(_ observer: Any) {
        guard let token = observer as? UUID else { return }
        lock.lock()
        let timer = timeObservers.removeValue(forKey: token)
        lock.unlock()
        timer?.cancel()
    }

    func observeAutomaticFlushes(_ handler: @escaping @Sendable (Double?) -> Void) -> NSObjectProtocol? {
        lock.lock()
        flushHandler = handler
        let activeFallback = fallback
        lock.unlock()
        return activeFallback?.observeAutomaticFlushes(handler)
    }

    deinit {
        if let fallbackFlushObserver {
            NotificationCenter.default.removeObserver(fallbackFlushObserver)
        }
    }
}
