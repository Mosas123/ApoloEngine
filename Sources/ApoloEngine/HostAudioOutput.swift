import AVFoundation
import Foundation

/// Abstraction over the output renderer/clock used by LibavcodecAudioHost.
/// D-1 only adds the AVSampleBuffer implementation; the PCM backend is D-2.
protocol HostAudioOutput: AnyObject, Sendable {
    var isReadyForMoreMediaData: Bool { get }
    var volume: Float { get set }
    var rate: Float { get }
    var delaysRateChangeUntilHasSufficientMediaData: Bool { get set }
    func enqueue(_ buffer: CMSampleBuffer)
    func flush()
    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping () -> Void)
    func stopRequestingMediaData()
    func currentTime() -> CMTime
    func setRate(_ rate: Float, time: CMTime)
    func addPeriodicTimeObserver(
        forInterval interval: CMTime,
        queue: DispatchQueue?,
        using block: @escaping @Sendable (CMTime) -> Void
    ) -> Any
    func removeTimeObserver(_ observer: Any)
    func observeAutomaticFlushes(
        _ handler: @escaping @Sendable (Double?) -> Void
    ) -> NSObjectProtocol?
}

final class AVSampleBufferHostOutput: HostAudioOutput, @unchecked Sendable {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()

    init() {
        synchronizer.addRenderer(renderer)
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = true
    }

    var isReadyForMoreMediaData: Bool { renderer.isReadyForMoreMediaData }
    var volume: Float {
        get { renderer.volume }
        set { renderer.volume = newValue }
    }
    var rate: Float { synchronizer.rate }
    var delaysRateChangeUntilHasSufficientMediaData: Bool {
        get { synchronizer.delaysRateChangeUntilHasSufficientMediaData }
        set { synchronizer.delaysRateChangeUntilHasSufficientMediaData = newValue }
    }

    func enqueue(_ buffer: CMSampleBuffer) {
        renderer.enqueue(buffer)
    }

    func flush() {
        renderer.flush()
    }

    func requestMediaDataWhenReady(
        on queue: DispatchQueue,
        using block: @escaping () -> Void
    ) {
        renderer.requestMediaDataWhenReady(on: queue, using: block)
    }

    func stopRequestingMediaData() {
        renderer.stopRequestingMediaData()
    }

    func currentTime() -> CMTime {
        synchronizer.currentTime()
    }

    func setRate(_ rate: Float, time: CMTime) {
        synchronizer.setRate(rate, time: time)
    }

    func addPeriodicTimeObserver(
        forInterval interval: CMTime,
        queue: DispatchQueue?,
        using block: @escaping @Sendable (CMTime) -> Void
    ) -> Any {
        synchronizer.addPeriodicTimeObserver(forInterval: interval, queue: queue, using: block)
    }

    func removeTimeObserver(_ observer: Any) {
        synchronizer.removeTimeObserver(observer)
    }

    func observeAutomaticFlushes(
        _ handler: @escaping @Sendable (Double?) -> Void
    ) -> NSObjectProtocol? {
        NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer,
            queue: nil
        ) { notification in
            let seconds = (notification.userInfo?[AVSampleBufferAudioRendererFlushTimeKey]
                as? NSValue)?.timeValue.seconds
            handler(seconds)
        }
    }
}
