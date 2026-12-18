import XCTest
@testable import ApoloEngine

final class LocalContainerSniffTests: XCTestCase {
    private func tempFile(name: String, bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sniff-\(UUID().uuidString)-\(name)")
        try Data(bytes).write(to: url)
        return url
    }

    func testOggMagicOverridesM4AExtension() throws {
        let url = try tempFile(name: "track.m4a", bytes: [0x4F, 0x67, 0x67, 0x53, 0, 2, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(ApoloEngine.sniffLocalContainer(url), .ogg)
        XCTAssertTrue(ApoloEngine.localContainerRequiresFFmpeg(url))
        XCTAssertFalse(ApoloEngine.supportsNativeLocal(url, hint: "audio/mp4"))
    }

    func testFlacAndEbmlForceFFmpeg() throws {
        let flac = try tempFile(name: "track.m4a", bytes: [0x66, 0x4C, 0x61, 0x43, 0, 0, 0, 0])
        let ebml = try tempFile(name: "track.m4a", bytes: [0x1A, 0x45, 0xDF, 0xA3, 0, 0, 0, 0])
        XCTAssertTrue(ApoloEngine.localContainerRequiresFFmpeg(flac))
        XCTAssertTrue(ApoloEngine.localContainerRequiresFFmpeg(ebml))
    }

    func testMP4MagicStaysNative() throws {
        let url = try tempFile(name: "track.m4a", bytes: [0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20])
        XCTAssertEqual(ApoloEngine.sniffLocalContainer(url), .mp4)
        XCTAssertFalse(ApoloEngine.localContainerRequiresFFmpeg(url))
        XCTAssertTrue(ApoloEngine.supportsNativeLocal(url, hint: "audio/mp4"))
    }

    func testUnknownMagicFallsBackToExtensionHeuristic() throws {
        let url = try tempFile(name: "track.m4a", bytes: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        XCTAssertEqual(ApoloEngine.sniffLocalContainer(url), .unknown)
        XCTAssertTrue(ApoloEngine.supportsNativeLocal(url, hint: "audio/mp4"))
    }
}
