import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.3f: compare the same local fixtures with and without AVPlayerHost.
/// Wall-clock timings include asynchronous rescheduling, not acoustic output.
final class B10AVFoundationIsolationAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_ISOLATION"] == "1")
    }

    @MainActor
    func testTrackLookupIsolation() async throws {
        let files = ["aac-stereo", "eac3-surround", "alac-stereo"]
        let modes = ["asset", "assetItem", "host"]
        for repetition in 0..<4 {
            for f in 0..<files.count {
                let file = files[(f + repetition) % files.count]
                for m in 0..<modes.count {
                    let mode = modes[(m + repetition + f) % modes.count]
                    try await audit(file: file, mode: mode, repetition: repetition)
                }
            }
        }
    }

    @MainActor
    private func audit(file: String, mode: String, repetition: Int) async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: file, withExtension: "mp4", subdirectory: "Fixtures/G0/B10Resilience"))
        let expectedChannels = file == "eac3-surround" ? 6 : 2
        var host: AVPlayerHost? = nil
        defer { host?.stop() }
        let asset: AVURLAsset
        var item: AVPlayerItem? = nil
        let assetMs: Double
        let itemMs: Double
        let tracksMs: Double
        let hostMs: Double
        let trackCount: Int
        let audio: AVAssetTrack
        if mode == "host" {
            let h = AVPlayerHost()
            host = h
            let player = try XCTUnwrap(Mirror(reflecting: h).children.first {
                $0.label == "player"
            }?.value as? AVQueuePlayer)
            let start = DispatchTime.now().uptimeNanoseconds
            await h.load(track: ApoloTrack(url: url, sourceMIMEType: file == "eac3-surround" ? "audio/eac3" : nil))
            hostMs = elapsed(start)
            h.pause()
            XCTAssertEqual(player.items().count, 1)
            item = try XCTUnwrap(player.currentItem)
            asset = try XCTUnwrap(item?.asset as? AVURLAsset)
            let t = try XCTUnwrap(Mirror(reflecting: h).children.first {
                $0.label == "b10AuditStages"
            }?.value as? [String: Double])
            assetMs = try XCTUnwrap(t["asset"]) - XCTUnwrap(t["reset"])
            itemMs = try XCTUnwrap(t["item"]) - XCTUnwrap(t["asset"])
            tracksMs = try XCTUnwrap(t["tracks"]) - XCTUnwrap(t["item"])
            // This second read is only a post-measurement identity check.
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            trackCount = tracks.count
            audio = try XCTUnwrap(tracks.first)
        } else {
            let start = DispatchTime.now().uptimeNanoseconds
            asset = AVURLAsset(url: url)
            assetMs = elapsed(start)
            let itemStart = DispatchTime.now().uptimeNanoseconds
            if mode == "assetItem" { item = AVPlayerItem(asset: asset) }
            itemMs = mode == "assetItem" ? elapsed(itemStart) : 0
            let trackStart = DispatchTime.now().uptimeNanoseconds
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            tracksMs = elapsed(trackStart)
            hostMs = -1
            trackCount = tracks.count
            audio = try XCTUnwrap(tracks.first)
        }
        // Keep AVPlayerItem alive through the measured query in assetItem mode.
        defer { withExtendedLifetime(item) {} }
        XCTAssertEqual(asset.url, url)
        XCTAssertEqual(trackCount, 1)
        let descriptions = try await audio.load(.formatDescriptions)
        let format = try XCTUnwrap(descriptions.first)
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        XCTAssertEqual(Int(asbd.mChannelsPerFrame), expectedChannels)
        XCTAssertTrue([assetMs, itemMs, tracksMs].allSatisfy { $0.isFinite && $0 >= 0 })
        let row: [String: Any] = [
            "schema": "apolo.b10.isolation.v1", "file": file, "mode": mode,
            "repetition": repetition, "assetMs": assetMs, "itemMs": itemMs,
            "tracksMs": tracksMs, "hostMs": hostMs, "trackCount": trackCount,
            "channels": Int(asbd.mChannelsPerFrame),
            "subtype": Int(CMFormatDescriptionGetMediaSubType(format))
        ]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-\(file)-\(mode)-\(repetition).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func elapsed(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}
