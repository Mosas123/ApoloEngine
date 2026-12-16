import AVFoundation
import CoreMedia
import Foundation

/// R6.1d-2a: HostAudioOutput adapter for the AVAudioEngine PCM backend. It is
/// not selected by LibavcodecAudioHost yet; the feature flag remains off.
final class PCMHostAudioOutput: HostAudioOutput, @unchecked Sendable {
    let format: PCMTransitionFormat
    private let renderer: AVAudioEnginePCMRenderer
    private let output: PCMTransitionOutput
    private let lock = NSLock()
    private var requestBlock: (() -> Void)?
    private var requestQueue: DispatchQueue?
    private var timeObservers: [UUID: DispatchSourceTimer] = [:]
    private var volumeValue: Float = 1
    private var fallback: AVSampleBufferHostOutput?
    private var flushHandler: (@Sendable (Double?) -> Void)?
    private var fallbackFlushObserver: NSObjectProtocol?

    init(format: PCMTransitionFormat = .stereo48k) {
        self.format = format
        self.renderer = AVAudioEnginePCMRenderer(format: format)
        self.output = PCMTransitionOutput(format: format, renderer: renderer)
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
        guard bufferMatchesFormat(buffer) else {
            // R6.2 safe fallback: a format outside the currently supported
            // PCM profile goes back to AVSampleBuffer instead of silently
            // dropping audio.
            ensureFallback().enqueue(buffer)
            requestNextIfNeeded()
            return
        }
        guard output.accept(buffer) > 0 else { return }
        requestNextIfNeeded()
    }

    func flush() {
        if let fallback {
            fallback.flush()
            return
        }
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
