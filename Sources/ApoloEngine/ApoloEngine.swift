import CoreMedia
import Foundation
import Observation

/// Music and streaming engine.
///
/// AVFoundation plays the codecs it handles. Everything else goes through
/// FFmpeg into an `AVSampleBufferAudioRenderer`, so Spatial Audio and Atmos
/// stay available on both routes.
///
/// Create one instance and keep it for the app's lifetime.
enum ApoloLocalContainer: String {
    case mp4
    case ogg
    case flac
    case ebml
    case mp3
    case adts
    case unknown

    var requiresFFmpeg: Bool {
        switch self {
        case .ogg, .flac, .ebml: return true
        default: return false
        }
    }

    var supportsNative: Bool? {
        switch self {
        case .mp4, .mp3, .adts: return true
        case .ogg, .flac, .ebml: return false
        case .unknown: return nil
        }
    }
}


@MainActor
@Observable
public final class ApoloEngine {
    public private(set) var state: PlaybackState = .idle
    public private(set) var media: MediaInfo?
    public private(set) var elapsed: TimeInterval = 0
    /// ICY track title for a direct live radio source, when available.
    public private(set) var liveTitle: String?

    /// Five-band EQ. Applied on both routes: the libavcodec chain and the
    /// AVPlayer `MTAudioProcessingTap`.
    public var equalizer: EqualizerSettings = .flat {
        didSet { applyProcessing() }
    }

    public var limiterEnabled: Bool = true {
        didSet { applyProcessing() }
    }

    /// Extra gain in dB, applied on top of any ReplayGain tag in the container.
    public var trackGainDB: Double = 0 {
        didSet { applyProcessing() }
    }

    private var metadataGainDB: Double?
    /// Incremented on every load/skip so a slow, superseded probe cannot
    /// overwrite the engine after the user moved on.
    private(set) var loadEpoch: UInt64 = 0

    @ObservationIgnored private let diagnosticEvents = AudioDiagnostics()
    private let host = AVPlayerHost()
    private let session: AudioSessionController
    private let nowPlaying = NowPlayingController()
    private let managesSystemMediaControls: Bool
    private let requiresFFmpeg: Bool
    private var libavHost: LibavcodecAudioHost?
    private var route: AudioRoute = .avPlayer
    private var metadata: NowPlayingMetadata?
    private var resumeAfterInterruption = false
    private var liveCancellation: LiveStreamCancellation?
    @ObservationIgnored private var finiteCancellation: FiniteReadCancellation?
    // Internal configuration seam for controlled finite-HTTP integration tests.
    // Public callers retain the Foundation default.
    @ObservationIgnored var finiteHTTPConfiguration: URLSessionConfiguration = .default
    // Internal opt-in for the consolidated acceptance branch. Public
    // playback uses the unchanged synchronous retirement by default.
    @ObservationIgnored var finiteAsyncReplacementEnabled = false
    @ObservationIgnored var finitePrefetchEnabled = false
    private let expandedRemotePrefetch: Bool
    public let playbackStabilityConfiguration: PlaybackStabilityConfiguration
    public let gaplessConfiguration: GaplessTransitionConfiguration
    public let boundaryRecordSink: BoundaryRecordSink
    @ObservationIgnored var finiteBoundedReceiveEnabled = false
    @ObservationIgnored var finiteCommittedPrefixEnabled = false
    @ObservationIgnored var finiteSourceRenewal: ((ApoloTrack) -> FiniteSourceRenewal?)?
    @ObservationIgnored private var finiteRetirementCommandEpoch: UInt64?
    private var livePlaylistResolverTask: Task<URL, Error>?
    private var livePlaylistPausedInFlight = false
    private var liveReconnectTask: Task<Void, Never>?
    private var liveRetryAttempts = 0
    private var liveRetryOpening = false
    private var livePlayingSince: Date?
    private var liveShouldPlay = true

    /// App-level callback when the host advances to the next queued track.
    public var onTrackChange: ((ApoloTrack) -> Void)?

    private var queue = PlayQueue()
    private var upcomingGeneration: UInt64 = 0

    /// Sources queued after the current one. The hosts advance into them on
    /// their own; the engine only keeps the Now Playing card in sync.
    public var nextTracks: [ApoloTrack] { queue.upcoming }
    public var currentTrack: ApoloTrack? { queue.current }

    /// `managesSystemMediaControls` registers the remote commands and the Now
    /// Playing card; `managesAudioSession` configures and observes
    /// `AVAudioSession`. Pass `false` for either when the host app owns it.
    /// Set `requiresFFmpeg` to disable native AVPlayer routing.
    /// `prefetchRemoteRanges` requests the next byte range in advance for finite HTTP sources.
    /// `expandedRemotePrefetch` permits a bounded larger read after successful prefetches.
    public init(
        managesSystemMediaControls: Bool = true,
        managesAudioSession: Bool = true,
        requiresFFmpeg: Bool = false,
        prefetchRemoteRanges: Bool = false,
        expandedRemotePrefetch: Bool = false,
        playbackStabilityConfiguration: PlaybackStabilityConfiguration = .standard,
        gaplessConfiguration: GaplessTransitionConfiguration = .inert,
        boundaryRecordSink: BoundaryRecordSink = InertBoundaryRecordSink()
    ) {
        self.managesSystemMediaControls = managesSystemMediaControls
        self.requiresFFmpeg = requiresFFmpeg
        self.playbackStabilityConfiguration = playbackStabilityConfiguration
        self.gaplessConfiguration = gaplessConfiguration
        self.boundaryRecordSink = boundaryRecordSink
        finitePrefetchEnabled = prefetchRemoteRanges
        let useExpandedPrefetch = prefetchRemoteRanges && expandedRemotePrefetch
        self.expandedRemotePrefetch = useExpandedPrefetch
        // B06: cap/spool full-body HTTP 200 responses and bound transfer for
        // finite remote reads by default; prefetch itself stays opt-in.
        finiteBoundedReceiveEnabled = true
        self.session = AudioSessionController(
            managesSession: managesAudioSession
        )

        host.onState = { [weak self] state in
            guard let self, self.route == .avPlayer else { return }
            self.apply(state)
        }
        host.onDiagnostic = { [weak diagnosticEvents] line in
            diagnosticEvents?.emit(line)
        }
        host.onTime = { [weak self] time in
            Task { @MainActor [weak self] in
                // A late AVPlayer tick must never overwrite the FFmpeg route
                // after a route switch (B07).
                guard let self, self.route == .avPlayer else { return }
                self.elapsed = time
            }
        }
        host.onNativeEndEvidence = { [weak self] evidence in
            guard let self, self.route == .avPlayer else { return }
            // No URLs, tokens, track IDs or metadata: numeric-only QA data.
            let position = evidence.position.map { String(format: "%.3f", $0) } ?? "unknown"
            let duration = evidence.duration.map { String(format: "%.3f", $0) } ?? "unknown"
            self.diagnosticEvents.emit(
                "renderer.nativeEOF position=\(position) duration=\(duration) origin=\(evidence.origin.rawValue)"
            )
        }
        host.onNativeClockTrace = { [weak self] trace in
            guard let self, self.route == .avPlayer else { return }
            let fmt: (TimeInterval) -> String = { String(format: "%.3f", $0) }
            self.diagnosticEvents.emit(
                "renderer.nativeClock kind=\(trace.kind.rawValue)"
                    + " pos=\(fmt(trace.position)) uptime=\(fmt(trace.uptimeSinceStart))"
                    + " rate=\(fmt(trace.playerRate)) status=\(trace.motion.rawValue)"
                    + " sampledWall=\(fmt(trace.sampledWall))"
                    + " sampledMedia=\(fmt(trace.sampledMedia))"
                    + " mediaExcess=\(fmt(trace.mediaExcessOverRate))"
                    + " maxJump=\(fmt(trace.largestSingleExcess))"
                    + " jumps=\(trace.jumpCount) gaps=\(trace.samplingGapCount)"
                    + " nonUnitRateSamples=\(trace.nonUnitRateSampleCount)"
            )
        }
        host.onNativeAccessSummary = { [weak self] watched, stalls in
            guard let self, self.route == .avPlayer else { return }
            let duration = watched.map { String(format: "%.3f", $0) } ?? "unknown"
            self.diagnosticEvents.emit(
                "renderer.nativeAccess watched=\(duration) stalls=\(stalls)"
            )
        }
        host.onTrackChange = { [weak self] in
            self?.advanceFromQueue()
        }
        host.onLiveTitle = { [weak self] title in
            guard let self, self.queue.current?.streamMode == .live else {
                return
            }
            self.liveTitle = title
        }
        nowPlaying.onPlay = { [weak self] in self?.play() }
        nowPlaying.onPause = { [weak self] in self?.pause() }
        nowPlaying.onToggle = { [weak self] in self?.togglePlayPause() }
        nowPlaying.onSeek = { [weak self] time in
            Task { await self?.seek(to: time) }
        }
        if managesSystemMediaControls {
            nowPlaying.activate()
        }

        session.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            self.resumeAfterInterruption = self.state == .playing
            if self.resumeAfterInterruption {
                if self.queue.current?.streamMode == .live {
                    self.liveShouldPlay = false
                    self.cancelLiveReconnect()
                }
                self.pauseInternal()
            }
        }
        session.onInterruptionEnded = { [weak self] shouldResume in
            guard let self, shouldResume, self.resumeAfterInterruption else {
                return
            }
            self.resumeAfterInterruption = false
            self.play()
        }
        session.onRouteLost = { [weak self] in
            self?.pause()
        }

        libavHost = LibavcodecAudioHost(
            onState: { [weak self] state, epoch, stamp in
                Task { @MainActor [weak self] in
                    guard let self, Self.acceptsDecoderCallback(
                        callbackEpoch: epoch,
                        engineEpoch: self.loadEpoch,
                        route: self.route
                    ), stamp?.isCurrent != false else { return }
                    self.apply(state)
                }
            },
            onTime: { [weak self] time, epoch, stamp in
                Task { @MainActor [weak self] in
                    guard let self, Self.acceptsDecoderCallback(
                        callbackEpoch: epoch,
                        engineEpoch: self.loadEpoch,
                        route: self.route
                    ), stamp?.isCurrent != false else { return }
                    self.elapsed = time
                }
            },
            onTrackChange: { [weak self] track, epoch, stamp in
                Task { @MainActor [weak self] in
                    guard let self, Self.acceptsDecoderCallback(
                        callbackEpoch: epoch,
                        engineEpoch: self.loadEpoch,
                        route: self.route
                    ), stamp?.isCurrent != false else { return }
                    self.advance(to: track)
                }
            },
            diagnostics: diagnosticEvents,
            playbackStabilityConfiguration: playbackStabilityConfiguration,
            gaplessConfiguration: gaplessConfiguration,
            boundaryRecordSink: boundaryRecordSink
        )
    }

    /// Optional sanitized network/decoder/renderer telemetry. The callback may
    /// run on a worker queue; it must be thread-safe and non-blocking.
    /// No source URL, cookies, authorization headers or track identifiers.
    public func setDiagnosticHandler(_ handler: (@Sendable (String) -> Void)?) {
        diagnosticEvents.setHandler(handler)
    }

    /// All queued libavcodec callbacks carry the source epoch. This prevents
    /// a previously cancelled station or song from changing the new state.
    nonisolated static func acceptsDecoderCallback(
        callbackEpoch: UInt64,
        engineEpoch: UInt64,
        route: AudioRoute
    ) -> Bool {
        route == .libavcodec && callbackEpoch == engineEpoch
    }

    public var currentTime: TimeInterval {
        switch route {
        case .avPlayer:
            return host.currentTime
        case .libavcodec:
            return libavHost?.currentTime ?? 0
        }
    }

    public var duration: TimeInterval {
        if queue.current?.streamMode == .live { return 0 }
        let hostDuration = host.duration
        return hostDuration > 0 ? hostDuration : (media?.duration ?? 0)
    }

    /// Snapshot for a diagnostics screen: route, codec and stream shape.
    public var diagnostics: PlaybackDiagnostics {
        let track = media?.audioTracks.first
        return PlaybackDiagnostics(
            route: route,
            container: media?.container,
            codec: track?.codec,
            sampleRate: track?.sampleRate,
            channels: track?.channels,
            isAtmos: track?.isAtmos ?? false,
            eac3JOCPassthrough: route == .libavcodec
                ? (libavHost?.eac3JOCPassthrough ?? false) : nil,
            duration: duration,
            state: state
        )
    }

    public var volume: Float {
        get {
            switch route {
            case .avPlayer: return host.volume
            case .libavcodec: return libavHost?.volume ?? 1
            }
        }
        set {
            host.volume = newValue
            libavHost?.volume = newValue
        }
    }

    /// Probes the source, then picks the playback route.
    ///
    /// The probe runs off the main actor because `avformat_open_input` and
    /// `avformat_find_stream_info` can block on a slow source.
    public func load(
        url: URL,
        httpHeaders: [String: String] = [:],
        metadata: NowPlayingMetadata? = nil,
        sourceMIMEType: String? = nil,
        isAtmos: Bool = false,
        streamMode: StreamMode = .onDemand,
        externalID: String? = nil,
        renewSource: (@Sendable () async throws -> URL)? = nil
    ) async throws {
        let track = ApoloTrack(
            url: url,
            httpHeaders: httpHeaders,
            metadata: metadata,
            sourceMIMEType: sourceMIMEType,
            isAtmos: isAtmos,
            streamMode: streamMode,
            externalID: externalID
        )
        cancelLiveReconnect()
        livePlaylistPausedInFlight = false
        liveRetryAttempts = 0
        liveRetryOpening = false
        livePlayingSince = nil
        liveShouldPlay = true
        queue.start(track)
        loadEpoch &+= 1
        try await startPlayback(track, epoch: loadEpoch, renewSource: renewSource)
    }

    /// Start a live broadcast through native HLS/MP3/AAC or FFmpeg Ogg/Opus,
    /// optionally resolving a bounded .m3u/.pls station playlist first.
    /// Live mode never seeks or treats an unknown duration as end-of-file.
    public func loadLive(
        url: URL,
        httpHeaders: [String: String] = [:],
        metadata: NowPlayingMetadata? = nil,
        sourceMIMEType: String? = nil
    ) async throws {
        try await load(
            url: url,
            httpHeaders: httpHeaders,
            metadata: metadata,
            sourceMIMEType: sourceMIMEType,
            streamMode: .live
        )
    }

    private func emitRouteDiagnostics(track: ApoloTrack, epoch: UInt64) {
        let local = track.url.isFileURL ? 1 : 0
        if local != 0 {
            let exists = FileManager.default.fileExists(atPath: track.url.path) ? 1 : 0
            var size: Int64 = -1
            if let attrs = try? FileManager.default.attributesOfItem(atPath: track.url.path),
               let number = attrs[.size] as? NSNumber {
                size = number.int64Value
            }
            var magic = "none"
            if let handle = try? FileHandle(forReadingFrom: track.url),
               let data = try? handle.read(upToCount: 12) {
                magic = data.map { String(format: "%02x", $0) }.joined()
                try? handle.close()
            }
            diagnosticEvents.emit(
                "engine.localSource epoch=\(epoch) exists=\(exists) size=\(size) magic=\(magic)"
            )
        }
        if local != 0, let kind = Self.sniffLocalContainer(track.url) {
            diagnosticEvents.emit(
                "engine.localContainer epoch=\(epoch) kind=\(kind.rawValue) forceFFmpeg=\(kind.requiresFFmpeg ? 1 : 0)"
            )
        }
        diagnosticEvents.emit(
            "engine.loadRequest epoch=\(epoch) local=\(local) requiresFFmpeg=\(requiresFFmpeg ? 1 : 0) routeHint=\(track.sourceMIMEType ?? "-")"
        )
    }

    private func startPlayback(
        _ track: ApoloTrack, epoch: UInt64,
        renewSource: (@Sendable () async throws -> URL)? = nil
    ) async throws {
        guard epoch == loadEpoch else { return }
        // Retire the previous manually selected finite source before probing
        // or queueing any host teardown. Pause and seek do not retire it.
        if finiteAsyncReplacementEnabled, route == .libavcodec,
           finiteCancellation != nil, track.streamMode != .live,
           isRemote(track.url), isExoticRemote(track.url, hint: track.sourceMIMEType),
           let libavHost {
            let retiringToken = finiteCancellation
            finiteCancellation = nil
            finiteRetirementCommandEpoch = epoch
            _ = await libavHost.retireFiniteSourceAndWait(additionalCancellation: retiringToken)
            if finiteRetirementCommandEpoch == epoch { finiteRetirementCommandEpoch = nil }
            // A newer command must not inherit the old token or be mutated
            // by this completion. The host independently checks its owner.
            guard epoch == loadEpoch else { return }
        } else {
            libavHost?.invalidateFiniteSources()
            finiteCancellation?.cancel()
            finiteCancellation = nil
        }
        // A stop or station switch cancels pending playlist fetches as well as
        // blocked FFmpeg reads. Old epochs cannot publish after cancellation.
        livePlaylistResolverTask?.cancel()
        livePlaylistResolverTask = nil
        livePlaylistPausedInFlight = false
        liveCancellation?.cancel()
        liveCancellation = nil
        state = .loading
        elapsed = 0
        media = nil
        metadata = track.metadata
        liveTitle = nil

        if track.streamMode == .live {
            // Resolve only explicit live station playlists. Keep the original
            // URL in the queue: retries re-resolve short-lived station links.
            // No playlist fetch ever occurs on normal music playback.
            let liveTrack: ApoloTrack
            if LiveStationPlaylist.isPlaylist(
                track.url, hint: track.sourceMIMEType
            ) {
                do {
                    let task = Task(priority: .userInitiated) {
                        try await LivePlaylistResolver.resolve(
                            url: track.url,
                            headers: track.httpHeaders
                        )
                    }
                    livePlaylistResolverTask = task
                    let endpoint = try await task.value
                    guard epoch == loadEpoch, liveShouldPlay else { return }
                    livePlaylistResolverTask = nil
                    let safeHeaders = LiveStationPlaylist.sameOrigin(
                        track.url, endpoint
                    ) ? track.httpHeaders : [:]
                    liveTrack = ApoloTrack(
                        url: endpoint,
                        httpHeaders: safeHeaders,
                        metadata: track.metadata,
                        // Strip playlist MIME, but keep an explicit legacy
                        // ICY transport override after resolving an M3U/PLS.
                        sourceMIMEType: Self.isLegacyICYHint(
                            track.sourceMIMEType
                        ) ? track.sourceMIMEType : nil,
                        streamMode: .live
                    )
                } catch {
                    guard epoch == loadEpoch, liveShouldPlay else { return }
                    livePlaylistResolverTask = nil
                    let cancellation = LiveStreamCancellation()
                    if case LivePlaylistResolver.Failure.httpStatus(let status) = error {
                        cancellation.recordHTTPStatus(status)
                    }
                    liveCancellation = cancellation
                    apply(.failed("Could not resolve live station playlist"))
                    throw error
                }
            } else {
                liveTrack = track
            }
            if !requiresFFmpeg, Self.supportsNativeLive(liveTrack.url, hint: liveTrack.sourceMIMEType) {
                guard epoch == loadEpoch else { return }
                try? session.activateMultichannel()
                metadataGainDB = nil
                applyProcessing()
                route = .avPlayer
                libavHost?.stop()
                await host.loadLive(track: liveTrack)
                refreshNowPlaying()
                return
            }

            guard Self.supportsFFmpegLive(liveTrack.url, hint: liveTrack.sourceMIMEType) else {
                host.stop()
                libavHost?.stop()
                state = .failed("Unsupported live radio format")
                throw ApoloError.unsupportedFormat
            }

            let cancellation = LiveStreamCancellation()
            liveCancellation = cancellation
            let onTitle: @Sendable (String) -> Void = { [weak self] title in
                Task { @MainActor [weak self] in
                    guard let self, self.loadEpoch == epoch else { return }
                    self.liveTitle = title
                }
            }
            let source: OpenedSource
            do {
                source = try await Task.detached(priority: .userInitiated) {
                    try OpenedSource.open(
                        url: liveTrack.url,
                        httpHeaders: liveTrack.httpHeaders,
                        isLive: true,
                        onICYTitle: onTitle,
                        liveCancellation: cancellation
                    )
                }.value
            } catch {
                if epoch == loadEpoch {
                    state = .failed("Could not open live audio")
                }
                throw error
            }
            guard epoch == loadEpoch, liveShouldPlay else {
                source.close()
                return
            }
            media = source.info
            try? session.activateMultichannel()
            metadataGainDB = source.info.trackGainDB
            applyProcessing()
            route = .libavcodec
            host.stop()
            libavHost?.load(source: source, isLive: true, epoch: epoch)
            refreshNowPlaying()
            return
        }

        emitRouteDiagnostics(track: track, epoch: epoch)
        // Apple-container audio stored inside the app sandbox does not need
        // a libavformat preflight. A file:// FFmpeg probe could fail before
        // AVPlayer was ever given the chance to open an ordinary M4A/MP3,
        // leaving the app reporting "Downloaded" without audible playback.
        // Keep FLAC, Ogg/Opus and uncommon formats on the FFmpeg route.
        //
        // Native and remote AVFoundation sources do not pass through FFmpeg's
        // network/probe transport; Spatial/Atmos audio remains untouched.
        if !requiresFFmpeg,
           Self.supportsNativeLocal(track.url, hint: track.sourceMIMEType)
            || (isRemote(track.url)
                && !isExoticRemote(track.url, hint: track.sourceMIMEType)) {

            guard epoch == loadEpoch else { return }
            try? session.activateMultichannel()
            metadataGainDB = nil
            applyProcessing()
            route = .avPlayer
            diagnosticEvents.emit(
                "engine.route route=avPlayer epoch=\(epoch) local=\(track.url.isFileURL ? 1 : 0) requiresFFmpeg=\(requiresFFmpeg ? 1 : 0)"
            )
            libavHost?.stop()
            await host.load(track: track)
            refreshNowPlaying()
            return
        }

        // Native Apple and live branches returned above. Only finite HTTP
        // sources on the FFmpeg route receive a new one-shot token.
        let finite = isRemote(track.url) ? FiniteReadCancellation(prefetchEnabled: finitePrefetchEnabled, boundedReceiveEnabled: finiteBoundedReceiveEnabled, expandedPrefetch: expandedRemotePrefetch) : nil
        finiteCancellation = finite
        let configuration = finiteHTTPConfiguration
        if let cached = MediaProbe.cachedInfo(
            url: track.url,
            httpHeaders: track.httpHeaders
        ) {
            media = cached
            try await applyRoute(
                track: track,
                info: cached,
                source: nil,
                epoch: epoch,
                finiteCancellation: finite,
                sessionConfiguration: configuration,
                renewSource: renewSource
            )
            return
        }

        let source: OpenedSource
        let diagnosticSink = diagnosticEvents
        do {
            source = try await Task.detached(priority: .userInitiated) {
                try OpenedSource.open(
                    url: track.url,
                    httpHeaders: track.httpHeaders,
                    sessionConfiguration: configuration,
                    diagnostics: diagnosticSink,
                    finiteCancellation: finite
                )
            }.value
        } catch {
            if finite?.isCancelled == true { throw CancellationError() }
            if epoch == loadEpoch {
                state = .failed("Could not open the source")
            }
            throw error
        }

        guard epoch == loadEpoch, finite?.isCancelled != true else {
            source.close()
            if finite?.isCancelled == true { throw CancellationError() }
            return
        }

        media = source.info
        MediaProbe.remember(
            source.info,
            url: track.url,
            httpHeaders: track.httpHeaders
        )
        try await applyRoute(
            track: track,
            info: source.info,
            source: source,
            epoch: epoch,
            finiteCancellation: finite,
            sessionConfiguration: configuration,
            renewSource: renewSource
        )
    }

    private func applyRoute(
        track: ApoloTrack,
        info: MediaInfo,
        source: OpenedSource?,
        epoch: UInt64,
        finiteCancellation: FiniteReadCancellation?,
        sessionConfiguration: URLSessionConfiguration,
        renewSource: (@Sendable () async throws -> URL)?
    ) async throws {
        guard epoch == loadEpoch, finiteCancellation?.isCancelled != true else {
            source?.close()
            if finiteCancellation?.isCancelled == true { throw CancellationError() }
            return
        }

        guard let audioTrack = info.audioTracks.first else {
            source?.close()
            state = .failed("No audio track")
            throw ApoloError.noAudioTrack
        }

        // A session failure degrades Spatial Audio, it must not strand the
        // engine in `.loading`.
        try? session.activateMultichannel()

        metadataGainDB = info.trackGainDB
        applyProcessing()

        let localForceFFmpeg = track.url.isFileURL
            && Self.localContainerRequiresFFmpeg(track.url)
        if localForceFFmpeg {
            diagnosticEvents.emit(
                "engine.routeOverride epoch=\(epoch) reason=container route=libavcodec"
            )
        }
        let codecRoute: AudioRoute = requiresFFmpeg || isRemote(track.url) || localForceFFmpeg
            ? .libavcodec
            : CodecSupport.route(
                forCodec: audioTrack.codec,
                container: info.container
            )
        switch codecRoute {
        case .avPlayer:
            diagnosticEvents.emit(
                "engine.route route=avPlayer epoch=\(epoch) local=\(track.url.isFileURL ? 1 : 0) requiresFFmpeg=\(requiresFFmpeg ? 1 : 0)"
            )
            source?.close()
            route = .avPlayer
            libavHost?.stop()
            await host.load(track: track)
        case .libavcodec:
            diagnosticEvents.emit(
                "engine.route route=libavcodec epoch=\(epoch) local=\(track.url.isFileURL ? 1 : 0) requiresFFmpeg=\(requiresFFmpeg ? 1 : 0)"
            )
            route = .libavcodec
            host.stop()
            let tracksCommittedPrefix = finiteCommittedPrefixEnabled && finiteCancellation != nil
            let renewal: FiniteSourceRenewal?
            if finiteCancellation == nil {
                renewal = nil
            } else if let renewSource {
                let headers = track.httpHeaders
                renewal = FiniteSourceRenewal {
                    let url = try await renewSource()
                    guard url.scheme?.lowercased() == "https" else { throw ApoloError.unsupportedFormat }
                    return .init(url: url, headers: headers)
                }
            } else {
                renewal = finiteSourceRenewal?(track)
            }
            if let source {
                libavHost?.load(source: source, epoch: epoch, finiteCancellation: finiteCancellation,
                                 sessionConfiguration: sessionConfiguration,
                                 tracksCommittedPrefix: tracksCommittedPrefix, renewal: renewal)
            } else {
                libavHost?.load(
                    url: track.url,
                    httpHeaders: track.httpHeaders,
                    epoch: epoch,
                    finiteCancellation: finiteCancellation,
                    sessionConfiguration: sessionConfiguration,
                    tracksCommittedPrefix: tracksCommittedPrefix,
                    renewal: renewal
                )
            }
        }

        refreshNowPlaying()
    }

    public func play() {
        resumeAfterInterruption = false
        if queue.current?.streamMode == .live {
            liveShouldPlay = true
            if livePlaylistPausedInFlight {
                livePlaylistPausedInFlight = false
                liveRetryAttempts = 0
                liveRetryOpening = false
                scheduleLiveReconnect()
                return
            }
            if case .failed = state {
                liveRetryAttempts = 0
                scheduleLiveReconnect()
                return
            }
        }
        switch route {
        case .avPlayer: host.play()
        case .libavcodec: libavHost?.play()
        }
    }

    public func pause() {
        resumeAfterInterruption = false
        if queue.current?.streamMode == .live {
            liveShouldPlay = false
            cancelLiveReconnect()
            if livePlaylistResolverTask != nil {
                livePlaylistResolverTask?.cancel()
                livePlaylistResolverTask = nil
                livePlaylistPausedInFlight = true
                loadEpoch &+= 1
            }
            if case .loading = state {
                liveCancellation?.cancel()
            }
        }
        pauseInternal()
    }

    private func pauseInternal() {
        switch route {
        case .avPlayer: host.pause()
        case .libavcodec: libavHost?.pause()
        }
    }

    public func togglePlayPause() {
        if state == .playing {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: TimeInterval) async {
        guard queue.current?.streamMode != .live,
              finiteRetirementCommandEpoch != loadEpoch else { return }
        switch route {
        case .avPlayer:
            await host.seek(to: seconds)
        case .libavcodec:
            libavHost?.seek(to: seconds)
        }
        elapsed = seconds
        refreshNowPlaying()
    }

    /// Queues a source to start when the current one ends, with no gap on the
    /// libavcodec route and no audible one on AVQueuePlayer.
    public func enqueueNext(_ track: ApoloTrack) async {
        guard queue.current?.streamMode != .live, !Task.isCancelled,
              finiteRetirementCommandEpoch != loadEpoch else { return }
        let reservationEpoch = loadEpoch
        let reservationGeneration = upcomingGeneration
        let reservationRoute = route
        queue.enqueue(track)

        var prepared = track
        prepared.effectiveGainDB = trackGainDB
        if !isRemote(track.url) {
            let info: MediaInfo?
            if let cached = MediaProbe.cachedInfo(
                url: track.url,
                httpHeaders: track.httpHeaders
            ) {
                info = cached
            } else {
                info = try? await Task.detached(priority: .utility) {
                    try MediaProbe.probe(
                        url: track.url,
                        httpHeaders: track.httpHeaders
                    )
                }.value
            }
            guard reservationEpoch == loadEpoch,
                  reservationGeneration == upcomingGeneration,
                  reservationRoute == route,
                  !Task.isCancelled else { return }
            if let info {
                prepared.media = info
                prepared.replayGainDB = info.trackGainDB
                prepared.effectiveGainDB = (info.trackGainDB ?? 0) + trackGainDB
                queue.replace(track, with: prepared)
            }
        }

        guard reservationEpoch == loadEpoch,
              reservationGeneration == upcomingGeneration,
              reservationRoute == route,
              !Task.isCancelled else { return }
        guard PreparedGaplessPolicy.canPrepareInActiveHost(
            route: route,
            requiresFFmpeg: requiresFFmpeg,
            isRemote: isRemote(track.url),
            isExoticRemote: isRemote(track.url)
                && isExoticRemote(track.url, hint: track.sourceMIMEType)
        ) else {
            diagnosticEvents.emit(
                "gapless.routeChangeDeclined epoch=\(loadEpoch) next=\(track.externalID ?? "unknown")"
            )
            return
        }
        switch route {
        case .avPlayer:
            await host.enqueueNext(prepared)
        case .libavcodec:
            libavHost?.enqueueNext(prepared)
        }
    }

    public func clearQueue() {
        upcomingGeneration &+= 1
        queue.clearUpcoming()
        host.clearUpcoming()
        libavHost?.clearNext()
    }

    /// Identity of the current queued track, used by the app to reject stale
    /// EOF events after the engine has already advanced on its own.
    public var currentExternalID: String? {
        queue.current?.externalID
    }

    /// True when the active route already holds a successor that can advance
    /// without the app resolving or reloading the source.
    public var hasPreparedNext: Bool {
        PreparedGaplessPolicy.hasPreparedNext(
            route: route,
            isLive: queue.current?.streamMode == .live,
            hasUpcoming: !queue.upcoming.isEmpty,
            avPlayerPrepared: host.hasPreparedNext,
            libavPrepared: libavHost?.hasPreparedNext == true
        )
    }

    /// Identity of the prepared successor, when the app supplied one.
    public var preparedNextExternalID: String? {
        hasPreparedNext ? queue.upcoming.first?.externalID : nil
    }

    /// Advances to the prepared native item. No fallback load: the caller must
    /// handle `false` with its normal resolve/load path. FFmpeg successors are
    /// committed at decoder EOF, so manual skips keep the reload path there.
    @discardableResult
    public func skipToPreparedNext() -> Bool {
        guard route == .avPlayer,
              hasPreparedNext,
              let next = queue.upcoming.first,
              host.skipToPreparedNext() else { return false }
        guard queue.advance() != nil else { return false }
        applyAdvanced(next)
        onTrackChange?(next)
        return true
    }

    /// Manual skip. Use a prepared native item when possible; otherwise
    /// reload through the normal route decision, so a codec change between
    /// tracks is handled.
    public func skipToNext() async throws {
        if skipToPreparedNext() { return }
        guard let next = queue.advance() else { return }
        cancelLiveReconnect()
        liveRetryAttempts = 0
        livePlayingSince = nil
        liveShouldPlay = true
        loadEpoch &+= 1
        try await startPlayback(next, epoch: loadEpoch)
    }

    public func skipToPrevious() async throws {
        guard let previous = queue.previous() else { return }
        cancelLiveReconnect()
        liveRetryAttempts = 0
        livePlayingSince = nil
        liveShouldPlay = true
        loadEpoch &+= 1
        try await startPlayback(previous, epoch: loadEpoch)
    }

    // Internal acceptance entrypoint; the existing public synchronous Stop
    // contract is unchanged. A false acknowledgement is not success.
    func stopFiniteAndWaitForAcceptance() async -> Bool {
        guard finiteAsyncReplacementEnabled, route == .libavcodec,
              finiteCancellation != nil, queue.current?.streamMode != .live,
              let libavHost else { return false }
        let epoch = loadEpoch
        let retiringToken = finiteCancellation
        finiteCancellation = nil
        finiteRetirementCommandEpoch = epoch
        let acknowledged = await libavHost.retireFiniteSourceAndWait(additionalCancellation: retiringToken)
        if finiteRetirementCommandEpoch == epoch { finiteRetirementCommandEpoch = nil }
        guard epoch == loadEpoch else { return false }
        stop()
        return acknowledged
    }

    func finiteOwnerReleasedForAcceptance() async -> Bool {
        guard let libavHost else { return false }
        return await libavHost.finiteOwnerReleasedForAcceptance()
    }

    func setFiniteCommitObserver(_ observer: (@Sendable (CMSampleBuffer, UInt64) -> Void)?) {
        libavHost?.setFiniteCommitObserver(observer)
    }

    public func stop() {
        cancelLiveReconnect()
        livePlaylistResolverTask?.cancel()
        livePlaylistResolverTask = nil
        livePlaylistPausedInFlight = false
        liveShouldPlay = false
        liveRetryAttempts = 0
        liveRetryOpening = false
        livePlayingSince = nil
        loadEpoch &+= 1
        libavHost?.invalidateFiniteSources()
        finiteCancellation?.cancel()
        finiteCancellation = nil
        liveCancellation?.cancel()
        liveCancellation = nil
        host.stop()
        libavHost?.stop()
        route = .avPlayer
        session.deactivate()
        if managesSystemMediaControls {
            nowPlaying.clear()
        }
        media = nil
        elapsed = 0
        liveTitle = nil
        state = .idle
        queue.clear()
        metadata = nil
    }

    private func advanceFromQueue() {
        guard let next = queue.advance() else { return }
        applyAdvanced(next)
        onTrackChange?(next)
    }

    private func advance(to track: ApoloTrack) {
        if !queue.consume(track) {
            queue.start(track)
        }
        applyAdvanced(track)
        onTrackChange?(track)
    }

    private func applyAdvanced(_ track: ApoloTrack) {
        metadata = track.metadata
        metadataGainDB = track.replayGainDB
        media = track.media
        elapsed = 0
        applyProcessing()
        refreshNowPlaying()
    }

    /// Common Apple-playable local formats may go straight to AVPlayer.
    /// Do not guess from duration or a server MIME. Explicit exotic hints
    /// and FLAC always retain the existing FFmpeg decode route.
    nonisolated static func sniffLocalContainer(_ url: URL) -> ApoloLocalContainer? {
        guard url.isFileURL,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count >= 4 else {
            return nil
        }
        let bytes = [UInt8](header)
        func ascii(_ range: Range<Int>) -> String {
            String(bytes: bytes[range], encoding: .ascii) ?? ""
        }
        if ascii(0 ..< 4) == "OggS" { return .ogg }
        if ascii(0 ..< 4) == "fLaC" { return .flac }
        if bytes[0] == 0x1A, bytes[1] == 0x45, bytes[2] == 0xDF, bytes[3] == 0xA3 {
            return .ebml
        }
        if bytes.count >= 8, ascii(4 ..< 8) == "ftyp" { return .mp4 }
        if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 { return .mp3 }
        if bytes[0] == 0xFF, (bytes[1] & 0xF6) == 0xF0 { return .adts }
        if bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 { return .mp3 }
        return .unknown
    }

    nonisolated static func localContainerRequiresFFmpeg(_ url: URL) -> Bool {
        sniffLocalContainer(url)?.requiresFFmpeg == true
    }

    nonisolated static func supportsNativeLocal(
        _ url: URL,
        hint: String? = nil
    ) -> Bool {
        guard url.isFileURL else { return false }
        if let kind = sniffLocalContainer(url), let native = kind.supportsNative {
            return native
        }
        let ext = url.pathExtension.lowercased()
        guard ["m4a", "m4b", "mp3", "aac", "mp4"].contains(ext) else {
            return false
        }
        let format = (hint ?? "").lowercased()
        return !["flac", "ogg", "opus", "webm", "matroska", "vorbis"]
            .contains { format.contains($0) }
    }

    private func isRemote(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// Remote containers AVFoundation cannot play. They go through FFmpeg over
    /// the HTTP AVIO. Live/segmented streams are excluded on purpose: the HTTP
    /// source downloads a finite file.
    private func isExoticRemote(_ url: URL, hint: String? = nil) -> Bool {
        Self.shouldUseFFmpegForRemote(url, hint: hint)
    }

    /// The native live route handles HLS and Apple-playable HTTP audio only.
    /// Explicit mode avoids misclassifying ordinary songs with unknown length.
    nonisolated static func supportsNativeLive(
        _ url: URL, hint: String? = nil
    ) -> Bool {
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { return false }
        let ext = url.pathExtension.lowercased()
        guard !["pls", "m3u", "xspf", "asx"].contains(ext) else { return false }
        // Explicit compatibility hint only. Normal live MP3/AAC keeps its
        // established AVFoundation path unless the caller opts into raw ICY.
        if Self.isLegacyICYHint(hint) { return false }
        return !shouldUseFFmpegForRemote(url, hint: hint)
    }

    /// Only exotic direct streams use the nonseekable FFmpeg live transport.
    /// Playlist URLs require a playlist resolver, not a byte-stream decoder.
    nonisolated static func supportsFFmpegLive(
        _ url: URL, hint: String? = nil
    ) -> Bool {
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { return false }
        let ext = url.pathExtension.lowercased()
        guard !["m3u", "m3u8", "pls", "xspf", "asx"].contains(ext) else {
            return false
        }
        return isLegacyICYHint(hint)
            || shouldUseFFmpegForRemote(url, hint: hint)
    }

    /// Force FFmpeg's live transport for a station known to use a non-HTTP
    /// ICY response line. This is not applied to normal on-demand audio.
    nonisolated private static func isLegacyICYHint(_ hint: String?) -> Bool {
        let type = (hint ?? "").lowercased()
            .split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
        return type == "application/x-icy" || type == "audio/x-icy"
    }

    /// True when a remote URL must go through FFmpeg. Local files are never
    /// included: local FLAC still plays through AVPlayer.
    nonisolated static func shouldUseFFmpegForRemote(
        _ url: URL,
        hint: String? = nil
    ) -> Bool {
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { return false }
        let normalizedHint = (hint ?? "").lowercased()
        if normalizedHint.contains("webm")
            || normalizedHint.contains("ogg")
            || normalizedHint.contains("opus")
            || normalizedHint.contains("matroska")
            || normalizedHint.contains("flac") {
            return true
        }
        if exoticRemoteExtensions.contains(url.pathExtension.lowercased()) {
            return true
        }
        // Signed CDN URLs often have no extension; the MIME query is the
        // reliable signal (YouTube: `mime=audio%2Fwebm`).
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let mime = components?.queryItems?
            .first { $0.name.lowercased() == "mime" }?
            .value?
            .lowercased() ?? ""
        return mime.contains("webm")
            || mime.contains("ogg")
            || mime.contains("opus")
            || mime.contains("matroska")
            || mime.contains("flac")
    }

    nonisolated private static let exoticRemoteExtensions: Set<String> = [
        "ape", "tta", "wv", "tak", "mpc", "mp+",
        "dsf", "dff", "dsdiff", "aiff", "aif", "wma", "mka",
        "webm", "weba", "ogg", "oga", "opus", "flac",
    ]

    private func applyProcessing() {
        let gain = (metadataGainDB ?? 0) + trackGainDB
        host.configure(
            equalizer: equalizer,
            limiterEnabled: limiterEnabled,
            trackGainDB: gain
        )
        libavHost?.configure(
            equalizer: equalizer,
            limiterEnabled: limiterEnabled,
            trackGainDB: gain
        )
    }

    private func cancelLiveReconnect() {
        liveReconnectTask?.cancel()
        liveReconnectTask = nil
    }

    /// Only reconnect explicitly-live sources. A new connection always opens
    /// a fresh demuxer; reconnecting at an arbitrary Ogg/Opus byte boundary
    /// would corrupt compressed packets.
    private func scheduleLiveReconnect() {
        guard liveShouldPlay,
              !liveRetryOpening,
              liveReconnectTask == nil,
              let track = queue.current,
              track.streamMode == .live,
              liveCancellation?.terminalHTTPStatus == nil,
              let delay = LiveRetryPolicy.delay(forAttempt: liveRetryAttempts + 1)
        else { return }

        liveRetryAttempts += 1
        let expectedEpoch = loadEpoch
        liveReconnectTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    for: .milliseconds(Int(delay * 1_000))
                )
            } catch {
                return
            }
            guard let self,
                  self.loadEpoch == expectedEpoch,
                  self.liveShouldPlay,
                  self.queue.current == track else { return }
            self.liveReconnectTask = nil
            self.liveRetryOpening = true
            self.loadEpoch &+= 1
            let retryEpoch = self.loadEpoch
            do {
                try await self.startPlayback(track, epoch: retryEpoch)
                self.liveRetryOpening = false
                if self.loadEpoch == retryEpoch,
                   case .failed = self.state {
                    self.scheduleLiveReconnect()
                }
            } catch {
                self.liveRetryOpening = false
                guard self.loadEpoch == retryEpoch,
                      self.liveShouldPlay else { return }
                self.apply(.failed("Live stream reconnect failed"))
            }
        }
    }

    private func apply(_ newState: PlaybackState) {
        state = newState
        if queue.current?.streamMode == .live {
            switch newState {
            case .playing:
                if livePlayingSince == nil { livePlayingSince = Date() }
                cancelLiveReconnect()
            case .failed:
                if LiveRetryPolicy.shouldResetBudget(
                    playingSince: livePlayingSince,
                    now: Date()
                ) {
                    liveRetryAttempts = 0
                }
                livePlayingSince = nil
                scheduleLiveReconnect()
            case .idle, .loading, .paused, .finished:
                break
            }
        }
        refreshNowPlaying()
    }

    private func refreshNowPlaying() {
        guard managesSystemMediaControls, let metadata else { return }
        nowPlaying.update(
            title: metadata.title,
            artist: metadata.artist,
            album: metadata.album,
            duration: duration,
            elapsed: elapsed,
            isPlaying: state == .playing,
            artworkData: metadata.artworkData
        )
    }
}


/// A lock-protected bridge for telemetry originating on FFmpeg/URLSession
/// workers. The host application owns storage, rate limiting and privacy.
final class AudioDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (String) -> Void)?

    func setHandler(_ newHandler: (@Sendable (String) -> Void)?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    func emit(_ event: String) {
        lock.lock()
        let callback = handler
        lock.unlock()
        callback?(event)
    }

    static func elapsedMs(since start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
}
