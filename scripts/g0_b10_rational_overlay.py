"""Runner-only B10.2d overlay; never commit altered production Swift files."""
from pathlib import Path
import subprocess

def guarded(path, sha):
    p = Path(path)
    got = subprocess.check_output(["git", "hash-object", str(p)], text=True).strip()
    assert got == sha, (path, got, sha)
    return p, p.read_text()

def replace(s, old, new):
    assert s.count(old) == 1, old
    return s.replace(old, new)

helper, h = guarded("Sources/ApoloEngine/EAC3Passthrough.swift", "520cfc874d75ec58d7b8e87b793fb5657849cd66")
decoder, d = guarded("Sources/ApoloEngine/AudioDecoder.swift", "c7bfd8fdf01c2e6c4ee6deea3babb46774340a96")
test, t = guarded("Tests/ApoloEngineTests/B10GenuineJOCAuditTests.swift", "d7580d7d75c89df838a15b83098513ec40d890f8")

h = replace(h, """    static func sampleBuffer(
        packet: UnsafePointer<AVPacket>,
        seconds: Double,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {""", """    static func sampleBuffer(
        packet: UnsafePointer<AVPacket>,
        seconds: Double,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        sampleBuffer(packet: packet, timestamp: CMTime(seconds: seconds, preferredTimescale: 90_000),
                     formatDescription: formatDescription)
    }

    // Experimental policy: quantize the existing Double offset once to 90k,
    // then combine with exact source ticks and round the combined rational once.
    // Missing PTS uses DTS, both missing preserve legacy source zero.
    // Invalid timebase / nonfinite offset / checked overflow return nil.
    static func diagnosticTimestamp(pts: Int64, dts: Int64, num: Int32, den: Int32,
                                    offsetSeconds: Double) -> CMTime? {
        guard num > 0, den > 0, offsetSeconds.isFinite,
              let offset = Int64(exactly: (offsetSeconds * 90_000).rounded(.toNearestOrAwayFromZero))
        else { return nil }
        let selected = pts != Int64.min ? pts : dts
        let ticks = selected == Int64.min ? 0 : selected
        let (source, o1) = ticks.multipliedReportingOverflow(by: Int64(num))
        let (scaled, o2) = source.multipliedReportingOverflow(by: 90_000)
        let (offsetNumerator, o3) = offset.multipliedReportingOverflow(by: Int64(den))
        let (combined, o4) = scaled.addingReportingOverflow(offsetNumerator)
        guard !o1, !o2, !o3, !o4 else { return nil }
        let divisor = Int64(den)
        let quotient = combined / divisor
        let remainder = combined % divisor
        let adjustment: Int64 = abs(remainder) * 2 >= divisor ? (remainder < 0 ? -1 : 1) : 0
        let (value, overflow) = quotient.addingReportingOverflow(adjustment)
        guard !overflow else { return nil }
        return CMTime(value: value, timescale: 90_000)
    }

    static func sampleBuffer(
        packet: UnsafePointer<AVPacket>,
        timestamp: CMTime,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {""")
h = replace(h, """presentationTimeStamp: CMTime(
                    seconds: seconds,
                    preferredTimescale: 90_000
                ),""", "presentationTimeStamp: timestamp,")

d = replace(d, "            let seconds = startSeconds(for: packet) + startOffsetSeconds\n\n            if passthroughMode", "            if passthroughMode")
d = replace(d, """            let buffer = EAC3Passthrough.sampleBuffer(
                packet: packet,
                seconds: seconds,
                formatDescription: format
            )""", """            guard let timestamp = EAC3Passthrough.diagnosticTimestamp(
                pts: packet.pointee.pts, dts: packet.pointee.dts,
                num: timeBase.num, den: timeBase.den, offsetSeconds: startOffsetSeconds
            ) else {
                av_packet_unref(packet)
                throw ApoloError.readFailed(code: -22)
            }
            let buffer = EAC3Passthrough.sampleBuffer(
                packet: packet,
                timestamp: timestamp,
                formatDescription: format
            )""")

# #270 integer oracle remains unchanged; direct candidate request is checked
# against it independently. The original float tolerance also remains a gate.
t = replace(t, """                let requested = CMTime(seconds: seconds, preferredTimescale: 90_000)
                let direct = try XCTUnwrap(EAC3Passthrough.sampleBuffer(
                    packet: p, seconds: seconds, formatDescription: try XCTUnwrap(directFormat)))""", """                let requested = try XCTUnwrap(EAC3Passthrough.diagnosticTimestamp(
                    pts: p.pointee.pts, dts: p.pointee.dts, num: tb.num, den: tb.den, offsetSeconds: 2))
                let direct = try XCTUnwrap(EAC3Passthrough.sampleBuffer(
                    packet: p, timestamp: requested, formatDescription: try XCTUnwrap(directFormat)))""")
t = replace(t, "                let seconds = times[times.count - 1] + 2\n", "")
t = replace(t, "            XCTAssertEqual(sourceHashMatches, ref.packets)", """            XCTAssertEqual(sourceHashMatches, ref.packets)
            XCTAssertEqual(rationalMatches, ref.packets)
            XCTAssertEqual(rationalUnavailable, 0)
            XCTAssertEqual(helperMatches, ref.packets)
            XCTAssertEqual(helperVsRequest, ref.packets)""")
t = replace(t, "    private func audit(_ ref: Reference, _ ext: String) throws {", """    func testRationalBoundaryVectors() throws {
        // Manual expected values, not computed with the candidate or its oracle.
        let none = Int64.min
        let cases: [(Int64, Int64, Int32, Int32, Double, Int64?)] = [
            (322560, 322560, 1, 90000, 2, 502560),
            (172032, 173568, 1, 48000, 2, 502560),
            (194320, 194320, 1, 90000, 2, 374320),
            (-1536, 0, 1, 48000, 2, 177120),
            (none, -2880, 1, 90000, 2, 177120),
            (none, none, 1, 90000, 2, 180000),
            (0, 0, 1, 90000, 0.125, 11250),
            (1, 0, 1, 180000, 0, 1),
            (-1, 0, 1, 180000, 0, -1),
            (-1, 0, 1, 180000, 1.0 / 90000, 1),
            (1, 0, 1, 180000, -1.0 / 90000, -1),
            (0, 0, 1, 90000, 0.000006, 1),
            (0, 0, 1, 90000, -0.000006, -1),
            (1, 0, 2, 3, 0, 60000),
            (0, 0, 0, 90000, 0, nil),
            (0, 0, 1, 0, 0, nil),
            (0, 0, 1, 90000, .nan, nil),
            (0, 0, 1, 90000, .infinity, nil),
            (Int64.max, 0, 1, 90000, 0, nil),
            (0, 0, 1, 90000, 1e20, nil)
        ]
        var matches = 0
        for (i, c) in cases.enumerated() {
            let result = EAC3Passthrough.diagnosticTimestamp(
                pts: c.0, dts: c.1, num: c.2, den: c.3, offsetSeconds: c.4)
            let match = result?.value == c.5 && (result == nil || result?.timescale == 90_000)
            if match { matches += 1 }
            XCTAssertTrue(match, "vector \\\\(i)")
        }
        print("G0_B10_VECTOR count=\\\\(cases.count) matches=\\\\(matches)")
    }

    private func audit(_ ref: Reference, _ ext: String) throws {""")
for p, s in [(helper,h),(decoder,d),(test,t)]:
    p.write_text(s)
print("B10.2d runner-only overlay applied; 3 guarded source files")
