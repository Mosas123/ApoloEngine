import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.3e: repeated internal native host timing observations, not acoustic
/// output. All Dolby files are conventional E-AC-3, never genuine JOC.
final class B10NativeLatencyAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_LATENCY"] == "1")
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
            .init(name: "noHint", file: "eac3-surround", mime: nil, flag: false, expectTap: true, candidateTap: false),
            .init(name: "dolbyHint", file: "eac3-surround", mime: "audio/eac3", flag: false, expectTap: false, candidateTap: false),
            .init(name: "alac", file: "alac-stereo", mime: nil, flag: false, expectTap: true, candidateTap: true)
        ]
        guard ProcessInfo.processInfo.environment["APOLO_G0_B10_POLICY"] == "verifiedAAC" else { return normal }
        return normal + [
            .init(name: "faultEmptyAAC", file: "aac-stereo", mime: "application/x-apolo-audit-empty", flag: false, expectTap: true, candidateTap: false)
        ]
    }

    @MainActor
    func testLoadItems() async throws {
        try await run(enqueue: false)
    }

    @MainActor
    func testEnqueueItems() async throws {
        try await run(enqueue: true)
    }

    @MainActor
    private func run(enqueue: Bool) async throws {
        let cases = scenarios
        for repetition in 0..<3 {
            for offset in 0..<cases.count {
                try await audit(cases[(offset + repetition) % cases.count], enqueue: enqueue, repetition: repetition)
            }
        }
    }

    @MainActor
    private func audit(_ scenario: Scenario, enqueue: Bool, repetition: Int) async throws {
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
        if enqueue {
            let lead = try fixture("aac-stereo")
            await host.load(url: lead, httpHeaders: [:])
            host.pause()
            XCTAssertEqual(player.items().count, 1)
        }
        let started = DispatchTime.now().uptimeNanoseconds
        if enqueue { await host.enqueueNext(track) } else { await host.load(track: track) }
        let hostMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let pauseStart = DispatchTime.now().uptimeNanoseconds
        if !enqueue { host.pause() }
        let pauseMs = enqueue ? 0 : Double(DispatchTime.now().uptimeNanoseconds - pauseStart) / 1_000_000
        XCTAssertEqual(player.items().count, enqueue ? 2 : 1)
        let timeline = try XCTUnwrap(Mirror(reflecting: host).children.first { $0.label == "b10AuditStages" }?.value as? [String: Double])
        let stages = ["entry", "reset", "asset", "item", "tracks", "format", "observers", "tap", "insert", "intent", "return"]
        XCTAssertEqual(Set(timeline.keys), Set(stages))
        let ordered = try stages.map { try XCTUnwrap(timeline[$0]) }
        XCTAssertTrue(ordered.allSatisfy { $0.isFinite && $0 >= 0 })
        for i in 1..<ordered.count { XCTAssertGreaterThanOrEqual(ordered[i], ordered[i - 1]) }
        XCTAssertLessThanOrEqual(ordered.last ?? .infinity, hostMs + 1)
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
            "schema": "apolo.b10.latency.v1",
            "policy": policy, "phase": enqueue ? "enqueue" : "load",
            "case": scenario.name, "tap": hasTap, "mix": hasMix,
            "expectedTap": expected, "subtype": Int(subtype),
            "channels": Int(asbd.mChannelsPerFrame),
            "items": player.items().count, "hostMs": hostMs, "pauseMs": pauseMs, "queryMs": queryMs, "queryMode": queryMode, "repetition": repetition, "timeline": timeline
        ], name: "\(policy)-\(enqueue ? "enqueue" : "load")-\(scenario.name)-\(repetition)")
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
