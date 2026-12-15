import Foundation

/// Pure decision for whether the active route can advance to a successor that
/// was already prepared. Keeping this out of the engine makes the mixed
/// AVPlayer/FFmpeg rules testable without a media host.
struct PreparedGaplessPolicy {
    static func hasPreparedNext(
        route: AudioRoute,
        isLive: Bool,
        hasUpcoming: Bool,
        avPlayerPrepared: Bool,
        libavPrepared: Bool
    ) -> Bool {
        guard !isLive, hasUpcoming else { return false }
        switch route {
        case .avPlayer:
            return avPlayerPrepared
        case .libavcodec:
            return libavPrepared
        }
    }

    /// A successor may only be inserted into the active host when that host
    /// can decode it. A route change must fall back to a fresh load instead of
    /// promising cross-host gapless continuity (B08).
    static func canPrepareInActiveHost(
        route: AudioRoute,
        requiresFFmpeg: Bool,
        isRemote: Bool,
        isExoticRemote: Bool
    ) -> Bool {
        switch route {
        case .avPlayer:
            return !requiresFFmpeg && (!isRemote || !isExoticRemote)
        case .libavcodec:
            return true
        }
    }
}
