import AVFoundation
import Foundation

/// R6.1: output boundary for the opt-in PCM transition path. It accepts
/// preallocated interleaved Float32 frames; nothing in the playback path
/// constructs it while the feature flag is off.
protocol PCMTransitionRendering: AnyObject, Sendable {
    var format: PCMTransitionFormat { get }
    var isPlaying: Bool { get }
    var canAccept: Bool { get }
    func prepare() throws
    @discardableResult
    func enqueue(_ samples: UnsafeBufferPointer<Float>) -> Bool
    func play()
    func pause()
    func stop()
    func currentTimeSeconds() -> TimeInterval
}

/// Reference AVAudioEngine adapter for the one supported PCM format.
/// Buffer allocation is still per enqueue in this R6.1 scaffold; R6.2 replaces
/// it with the bounded PCM ring/preallocated buffers before any default use.
final class AVAudioEnginePCMRenderer: PCMTransitionRendering, @unchecked Sendable {
    let format: PCMTransitionFormat
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let audioFormat: AVAudioFormat
    private let lock = NSLock()
    private var prepared = false
    private var storedVolume: Float = 1

    init(format: PCMTransitionFormat = .stereo48k) {
        precondition(format.isValid, "invalid PCM format")
        self.format = format
        self.audioFormat = AVAudioFormat(
            standardFormatWithSampleRate: Double(format.sampleRate),
            channels: AVAudioChannelCount(format.channels)
        )!
    }

    var isPlaying: Bool { player.isPlaying }
    var canAccept: Bool { true }
    var volume: Float {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedVolume
        }
        set {
            lock.lock()
            storedVolume = newValue
            let ready = prepared
            lock.unlock()
            if ready { player.volume = newValue }
        }
    }

    func prepare() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !prepared else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: audioFormat)
        player.volume = storedVolume
        engine.prepare()
        try engine.start()
        prepared = true
    }

    @discardableResult
    func enqueue(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        // AVAudioPlayerNode requires the engine graph to exist before the
        // first scheduled buffer, including when the host enqueues PCM before
        // the first play/setRate call.
        try? prepare()
        let channels = format.channels
        guard samples.count > 0, samples.count % channels == 0 else { return false }
        let frames = samples.count / channels
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: audioFormat,
            frameCapacity: AVAudioFrameCount(frames)
        ) else { return false }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let channelData = buffer.floatChannelData else { return false }
        for frame in 0 ..< frames {
            for channel in 0 ..< channels {
                channelData[channel][frame] = samples[frame * channels + channel]
            }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        return true
    }

    private func preparedSnapshot() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return prepared
    }

    func play() {
        if !preparedSnapshot() { try? prepare() }
        player.play()
    }

    func pause() {
        player.pause()
    }

    func stop() {
        player.stop()
        engine.stop()
        lock.lock()
        prepared = false
        lock.unlock()
    }

    func currentTimeSeconds() -> TimeInterval {
        guard preparedSnapshot(), let nodeTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: nodeTime) else {
            return 0
        }
        return Double(playerTime.sampleTime) / Double(playerTime.sampleRate)
    }
}
