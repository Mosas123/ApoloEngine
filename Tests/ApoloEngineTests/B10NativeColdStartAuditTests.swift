import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.3g: first measured lookup in a fresh XCTest process and repeat lookup.
/// Wall-clock timings include asynchronous rescheduling, not acoustic output.
final class B10NativeColdStartAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_COLD"] == "1")
    }

    private static let processToken = UUID().uuidString

    @MainActor
    func testColdWarm() async throws {
        let env = ProcessInfo.processInfo.environment
        let arm = try XCTUnwrap(env["APOLO_G0_B10_ARM"])
        let file = try XCTUnwrap(env["APOLO_G0_B10_TARGET"])
        let repetition = try XCTUnwrap(Int(env["APOLO_G0_B10_REP"] ?? ""))
        XCTAssertTrue(["coldAsset", "coldHost", "prewarmHost"].contains(arm))
        XCTAssertTrue(["aac-stereo", "eac3-surround"].contains(file))
        XCTAssertTrue((0..<2).contains(repetition))
        var prewarmMs: Double = 0
        if arm == "prewarmHost" {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "alac-stereo", withExtension: "mp4", subdirectory: "Fixtures/G0/B10Resilience"))
            let start = DispatchTime.now().uptimeNanoseconds
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            prewarmMs = elapsed(start)
            XCTAssertEqual(tracks.count, 1)
        }
        let mode = arm == "coldAsset" ? "asset" : "host"
        let firstStart = DispatchTime.now().uptimeNanoseconds
        let first = try await audit(file: file, mode: mode)
        let firstFullMs = elapsed(firstStart)
        let secondStart = DispatchTime.now().uptimeNanoseconds
        let second = try await audit(file: file, mode: mode)
        let secondFullMs = elapsed(secondStart)
        let row: [String: Any] = [
            "schema": "apolo.b10.cold.v1", "arm": arm, "file": file,
            "repetition": repetition, "processToken": Self.processToken,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "prewarmMs": prewarmMs, "first": first, "second": second,
            "firstFullMs": firstFullMs, "secondFullMs": secondFullMs
        ]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-\(arm)-\(file)-\(repetition).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func audit(file: String, mode: String) async throws -> [String: Any] {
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
        return [
            "assetMs": assetMs, "itemMs": itemMs, "tracksMs": tracksMs,
            "hostMs": hostMs, "trackCount": trackCount,
            "channels": Int(asbd.mChannelsPerFrame),
            "subtype": Int(CMFormatDescriptionGetMediaSubType(format))
        ]
    }

    private func elapsed(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}
