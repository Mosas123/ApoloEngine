import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.3d: compare actual AVPlayerItem audioMix and format-read resilience, not acoustic
/// output. All Dolby files are conventional E-AC-3, never genuine JOC.
final class B10NativeResilienceAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_RESILIENCE"] == "1")
    }

    private struct Scenario {
        let name: String
        let file: String
        let mime: String?
        let flag: Bool
        let expectTap: Bool
        let candidateTap: Bool
        var injected: Bool { name.hasPrefix("fault") }
    }

    private var scenarios: [Scenario] {
        let normal: [Scenario] = [
            .init(name: "aac", file: "aac-stereo", mime: nil, flag: false, expectTap: true, candidateTap: true),
            .init(name: "aacWrongMIME", file: "aac-stereo", mime: "audio/eac3", flag: false, expectTap: false, candidateTap: false),
            .init(name: "aacFlag", file: "aac-stereo", mime: nil, flag: true, expectTap: false, candidateTap: false),
            .init(name: "noHint", file: "eac3-surround", mime: nil, flag: false, expectTap: true, candidateTap: false),
            .init(name: "dolbyHint", file: "eac3-surround", mime: "audio/eac3", flag: false, expectTap: false, candidateTap: false),
            .init(name: "genericHint", file: "eac3-surround", mime: "audio/mp4", flag: false, expectTap: true, candidateTap: false),
            .init(name: "syntheticFlag", file: "eac3-surround", mime: nil, flag: true, expectTap: false, candidateTap: false),
            .init(name: "ac3NoHint", file: "ac3-surround", mime: nil, flag: false, expectTap: true, candidateTap: false),
            .init(name: "alac", file: "alac-stereo", mime: nil, flag: false, expectTap: true, candidateTap: true),
            .init(name: "alacWrongMIME", file: "alac-stereo", mime: "audio/eac3", flag: false, expectTap: false, candidateTap: false),
            .init(name: "aacMono", file: "aac-mono", mime: nil, flag: false, expectTap: true, candidateTap: true)
        ]
        guard ProcessInfo.processInfo.environment["APOLO_G0_B10_POLICY"] == "verifiedAAC" else { return normal }
        return normal + [
            .init(name: "faultErrorAAC", file: "aac-stereo", mime: "application/x-apolo-audit-error", flag: false, expectTap: true, candidateTap: false),
            .init(name: "faultEmptyAAC", file: "aac-stereo", mime: "application/x-apolo-audit-empty", flag: false, expectTap: true, candidateTap: false),
            .init(name: "faultErrorDolby", file: "eac3-surround", mime: "application/x-apolo-audit-error", flag: false, expectTap: true, candidateTap: false),
            .init(name: "faultEmptyDolby", file: "eac3-surround", mime: "application/x-apolo-audit-empty", flag: false, expectTap: true, candidateTap: false)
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
        XCTAssertEqual(stream.codec, scenario.file.components(separatedBy: "-").first)
        let host = AVPlayerHost()
        defer { host.stop() }
        // Test-only reflection avoids modifying the production host to expose
        // its queue. Fail explicitly if the private implementation changes.
        let player = try XCTUnwrap(Mirror(reflecting: host).children.first {
            $0.label == "player"
        }?.value as? AVQueuePlayer)
        let track = ApoloTrack(url: url, sourceMIMEType: scenario.mime, isAtmos: scenario.flag)
        var started = DispatchTime.now().uptimeNanoseconds
        if enqueue {
            let lead = try fixture("aac-stereo")
            await host.load(url: lead, httpHeaders: [:])
            host.pause()
            XCTAssertEqual(player.items().count, 1)
            started = DispatchTime.now().uptimeNanoseconds
            await host.enqueueNext(track)
            XCTAssertEqual(player.items().count, 2)
        } else {
            await host.load(track: track)
            host.pause()
            XCTAssertEqual(player.items().count, 1)
        }
        let hostMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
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
        let policy = try XCTUnwrap(ProcessInfo.processInfo.environment["APOLO_G0_B10_POLICY"])
        XCTAssertTrue(["current", "verifiedAAC"].contains(policy))
        let expected = policy == "current" ? scenario.expectTap : (!scenario.injected && scenario.file.hasPrefix("aac-") ? true : scenario.candidateTap)
        XCTAssertEqual(hasMix, expected)
        XCTAssertEqual(hasTap, expected)
        let queryMs = Mirror(reflecting: host).children.first { $0.label == "b10AuditQueryMs" }?.value as? Double ?? -1
        let queryMode = Mirror(reflecting: host).children.first { $0.label == "b10AuditQueryMode" }?.value as? String ?? "notQueried"
        XCTAssertTrue(hostMs.isFinite && hostMs >= 0)
        if policy == "verifiedAAC" {
            XCTAssertTrue(queryMs.isFinite && queryMs >= 0)
            XCTAssertEqual(queryMode, scenario.name.hasPrefix("faultError") ? "error" : scenario.name.hasPrefix("faultEmpty") ? "empty" : "real")
        } else { XCTAssertEqual(queryMs, -1) }
        try record([
            "schema": "apolo.b10.resilience.v1",
            "policy": policy, "phase": enqueue ? "enqueue" : "load",
            "case": scenario.name, "tap": hasTap, "mix": hasMix,
            "expectedTap": expected, "subtype": Int(subtype),
            "channels": Int(asbd.mChannelsPerFrame),
            "items": player.items().count, "hostMs": hostMs, "queryMs": queryMs, "queryMode": queryMode
        ], name: "\(policy)-\(enqueue ? "enqueue" : "load")-\(scenario.name)")
    }

    private func record(_ fields: [String: Any], name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "B10-\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures/G0/B10Resilience"))
    }
}
