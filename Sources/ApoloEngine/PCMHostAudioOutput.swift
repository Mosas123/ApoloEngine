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

    init(format: PCMTransitionFormat = .stereo48k) {
        self.format = format
        self.renderer = AVAudioEnginePCMRenderer(format: format)
        self.output = PCMTransitionOutput(format: format, renderer: renderer)
    }

    var isReadyForMoreMediaData: Bool { renderer.canAccept }

    var volume: Float {
        get { lock.lock(); defer { lock.unlock() }; return volumeValue }
        set {
            lock.lock()
            volumeValue = newValue
            lock.unlock()
            renderer.volume = newValue
        }
    }

    var rate: Float { renderer.isPlaying ? 1 : 0 }

    var delaysRateChangeUntilHasSufficientMediaData: Bool {
        get { false }
        set { _ = newValue }
    }

    func enqueue(_ buffer: CMSampleBuffer) {
        guard let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              Int(asbd.mSampleRate) == format.sampleRate,
              Int(asbd.mChannelsPerFrame) == format.channels else { return }
        guard output.accept(buffer) > 0 else { return }
        requestNextIfNeeded()
    }

    func flush() {
        output.flush()
        renderer.stop()
    }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping () -> Void) {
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
        lock.unlock()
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
        CMTime(seconds: renderer.currentTimeSeconds(), preferredTimescale: 600)
    }

    func setRate(_ rate: Float, time: CMTime) {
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
        nil
    }
}
