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
}
