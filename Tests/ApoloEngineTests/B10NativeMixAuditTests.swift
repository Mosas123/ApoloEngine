import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.3a: inspect actual AVPlayerItem audioMix configuration, not acoustic
/// output. All Dolby files are conventional E-AC-3, never genuine JOC.
final class B10NativeMixAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_NATIVE"] == "1")
    }

    private struct Scenario {
        let name: String
        let file: String
        let mime: String?
        let flag: Bool
        let expectTap: Bool
    }

    private var scenarios: [Scenario] {
        [
            .init(name: "aac", file: "aac-stereo", mime: nil, flag: false, expectTap: true),
            .init(name: "noHint", file: "eac3-surround", mime: nil, flag: false, expectTap: true),
            .init(name: "dolbyHint", file: "eac3-surround", mime: "audio/eac3", flag: false, expectTap: false),
            .init(name: "genericHint", file: "eac3-surround", mime: "audio/mp4", flag: false, expectTap: true),
            .init(name: "syntheticFlag", file: "eac3-surround", mime: nil, flag: true, expectTap: false)
        ]
    }

    @MainActor
    func testLoadItems() async throws {
        for scenario in scenarios { try await audit(scenario, enqueue: false) }
    }

    @MainActor
    func testEnqueueItems() async throws {
        for scenario in scenarios { try await audit(scenario, enqueue: true) }
    }

    @MainActor
    private func audit(_ scenario: Scenario, enqueue: Bool) async throws {
        let url = try fixture(scenario.file)
        let info = try MediaProbe.probe(url: url)
        let stream = try XCTUnwrap(info.audioTracks.first)
        XCTAssertFalse(stream.isAtmos)
        XCTAssertEqual(stream.codec, scenario.file == "aac-stereo" ? "aac" : "eac3")
        let host = AVPlayerHost()
        defer { host.stop() }
        // Test-only reflection avoids modifying the production host to expose
        // its queue. Fail explicitly if the private implementation changes.
        let player = try XCTUnwrap(Mirror(reflecting: host).children.first {
            $0.label == "player"
        }?.value as? AVQueuePlayer)
        let track = ApoloTrack(url: url, sourceMIMEType: scenario.mime, isAtmos: scenario.flag)
        if enqueue {
            let lead = try fixture("aac-stereo")
            await host.load(url: lead, httpHeaders: [:])
            host.pause()
            XCTAssertEqual(player.items().count, 1)
            await host.enqueueNext(track)
            XCTAssertEqual(player.items().count, 2)
        } else {
            await host.load(track: track)
            host.pause()
            XCTAssertEqual(player.items().count, 1)
        }
        let item = try XCTUnwrap(player.items().last)
        let asset = try XCTUnwrap(item.asset as? AVURLAsset)
        XCTAssertEqual(asset.url, url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let audio = try XCTUnwrap(tracks.first)
        let formats = try await audio.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        let subtype = CMFormatDescriptionGetMediaSubType(format)
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        let hasMix = item.audioMix != nil
        let hasTap = item.audioMix?.inputParameters.contains { $0.audioTapProcessor != nil } ?? false
        XCTAssertEqual(Int(asbd.mChannelsPerFrame), stream.channels)
        // Observational: report discrepancies in actual mix vs source policy.
        // The synthetic caller flag is a negative audio fixture, not JOC.
        print("G0_B10_NATIVE phase=\(enqueue ? "enqueue" : "load") case=\(scenario.name) codec=\(stream.codec) profileAtmos=\(stream.isAtmos) callerAtmos=\(scenario.flag) subtype=\(subtype) channels=\(asbd.mChannelsPerFrame) mix=\(hasMix) tap=\(hasTap) expectedTap=\(scenario.expectTap) policyMatch=\(hasTap == scenario.expectTap) items=\(player.items().count)")
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures/G0/B10Native"))
    }
}
