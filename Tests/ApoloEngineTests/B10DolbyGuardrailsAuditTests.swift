import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
@testable import ApoloEngine

/// B10.4d: varied duration and fail-closed offline projection; seek ramp isolation.
/// No JOC, no renderer, and no claim of sample-exact seek.
final class B10DolbyGuardrailsAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_DOLBY_GUARDS"] == "1")
    }

    private struct Frame {
        let pts: Int64
        let count: Int
        let pcm: [Float]
    }

    func testMP4() throws { try auditContainer("mp4") }
    func testMatroska() throws { try auditContainer("mkv") }

    private func auditContainer(_ ext: String) throws {
        for (file, codec, channels) in [
            ("eac3-stereo", "eac3", 2),
            ("eac3-surround", "eac3", 6),
            ("ac3-surround", "ac3", 6)
        ] {
            for length in [48000, 48896, 48944] {
                try audit(file: file, codec: codec, channels: channels, length: length, ext: ext)
            }
        }
    }

    // Accept only this evidence pattern. Unknown duration, conflicting
    // metadata, or unrelated discontinuities must not cause a trim.
    private func candidate(raw: Int, packets: Int, skip: Int, discard: Int,
                           first: Int, last: Int, firstGap: Int64, otherGap: Int64,
                           duration: Int?, trusted: Bool) -> Int? {
        guard packets >= 2, (0..<1536).contains(skip), (0..<1536).contains(discard),
              raw == packets * 1536 - skip - discard,
              first == 1536 - skip, last == 1536 - discard,
              firstGap == Int64(skip), otherGap == 0,
              trusted, let duration, duration > 0, duration <= raw,
              raw - duration < last else { return nil }
        // Explicit final discard and duration must not conflict.
        guard discard == 0 || duration == raw else { return nil }
        return duration
    }

    private func audit(file: String, codec: String, channels: Int, length: Int, ext: String) throws {
        let name = "\(file)-\(length)"
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/G0/B10DolbyGuardrails"))
        let stream = try XCTUnwrap(try MediaProbe.probe(url: url).audioTracks.first)
        XCTAssertEqual(stream.codec, codec)
        XCTAssertEqual(stream.channels, channels)
        XCTAssertEqual(stream.sampleRate, 48000)
        XCTAssertFalse(stream.isAtmos)
        let decoder = AudioDecoder()
        defer { decoder.close() }
        decoder.limiterEnabled = false
        try decoder.open(url: url, httpHeaders: [:])
        let reference = try drain(decoder, channels: channels)
        let demux = try packetEvidence(url)
        let firstPacket = try XCTUnwrap(demux["first"] as? [String: Any])
        let lastPacket = try XCTUnwrap(demux["last"] as? [String: Any])
        let skip = firstPacket["skipSamples"] as? Int ?? 0
        let discard = lastPacket["discardPadding"] as? Int ?? 0
        let packets = try XCTUnwrap(demux["packets"] as? Int)
        let raw = reference.reduce(0) { $0 + $1.count }
        let first = try XCTUnwrap(reference.first).count
        let last = try XCTUnwrap(reference.last).count
        let gaps = zip(reference, reference.dropFirst()).map { $1.pts - $0.pts - Int64($0.count) }
        let firstGap = gaps.first ?? 0
        let otherGap = gaps.dropFirst().map { abs($0) }.max() ?? 0
        let trusted = ext == "mp4" ? (demux["streamStart"] as? Int64 == 0 && demux["timeBaseNum"] as? Int == 1 && demux["timeBaseDen"] as? Int == 48000) : true
        // MKV packet-count-derived duration is a controlled fixture hypothesis,
        // not a general runtime trust decision.
        let declared = ext == "mp4" ? (demux["streamDuration"] as? Int64).flatMap { Int(exactly: $0) } : raw
        let effective = candidate(raw: raw, packets: packets, skip: skip, discard: discard,
                                  first: first, last: last, firstGap: firstGap,
                                  otherGap: otherGap, duration: declared, trusted: trusted)
        let pcm = reference.flatMap { $0.pcm }
        // Fail closed: keep the original timeline and PCM if rejected.
        let policyCount = effective ?? raw
        var projected: [Frame] = []
        var cursor = 0
        if effective != nil {
            for f in reference {
                let keep = min(f.count, policyCount - cursor)
                if keep <= 0 { break }
                projected.append(Frame(pts: Int64(cursor), count: keep, pcm: Array(f.pcm.prefix(keep * channels))))
                cursor += keep
            }
        } else { projected = reference; cursor = raw }
        XCTAssertEqual(projected.flatMap { $0.pcm }, Array(pcm.prefix(policyCount * channels)))
        let guardCases: [(String, Int?, Bool, Int64)] = [
            ("missing", nil, true, otherGap),
            ("untrusted", declared, false, otherGap),
            ("zero", 0, true, otherGap),
            ("tooLong", raw + 1, true, otherGap),
            ("excessTrim", raw - last, true, otherGap),
            ("interiorGap", declared, true, 1)
        ]
        var rejected: [String] = []
        for (label, value, trust, gap) in guardCases {
            let result = candidate(raw: raw, packets: packets, skip: skip, discard: discard,
                                   first: first, last: last, firstGap: firstGap,
                                   otherGap: gap, duration: value, trusted: trust)
            XCTAssertNil(result, label)
            if result == nil { rejected.append(label) }
        }
        try record([
            "schema": "apolo.b10.dolbyguards.v1", "kind": "linear",
            "container": ext, "file": file, "length": length, "channels": channels,
            "rawSamples": raw, "declared": declared ?? -1, "accepted": effective != nil,
            "effectiveSamples": policyCount, "matchesSourceLength": policyCount == length,
            "trimmed": raw - policyCount, "skip": skip, "discard": discard,
            "rawGap": maxGap(reference), "projectedGap": maxGap(projected),
            "firstPTS": projected.first?.pts ?? -1, "endPTS": projected.last.map { $0.pts + Int64($0.count) } ?? -1,
            "rejected": rejected, "demux": demux
        ], name: "\(ext)-\(name)-linear")

        // Real seek to -32 ms versus a fresh sequential reference.
        // Separate first 144 physical output frames from later differences.
        let fresh = AudioDecoder()
        defer { fresh.close() }
        fresh.limiterEnabled = false
        try fresh.open(url: url, httpHeaders: [:])
        _ = try XCTUnwrap(fresh.readNextBuffer())
        try fresh.seek(to: -0.032)
        let seeked = try drain(fresh, channels: channels)
        let aligned = seeked.map { $0.pts } == reference.map { $0.pts } && seeked.map { $0.count } == reference.map { $0.count }
        let actual = seeked.flatMap { $0.pcm }
        var firstPeak = 0.0
        var laterPeak = 0.0
        var firstDifferent = -1
        var lastDifferent = -1
        var laterDifferent = 0
        var compared = 0
        if aligned {
            XCTAssertEqual(actual.count, pcm.count)
            for i in 0..<min(actual.count, pcm.count) {
                let error = abs(Double(actual[i]) - Double(pcm[i]))
                let frame = i / channels
                compared += 1
                if frame < 144 { firstPeak = max(firstPeak, error) }
                else { laterPeak = max(laterPeak, error); if error > 0 { laterDifferent += 1 } }
                if error > 0 {
                    if firstDifferent == -1 { firstDifferent = frame }
                    lastDifferent = frame
                }
            }
        }
        try record([
            "schema": "apolo.b10.dolbyguards.v1", "kind": "history",
            "container": ext, "file": file, "length": length, "channels": channels,
            "aligned": aligned, "compared": compared, "first144Peak": firstPeak,
            "laterPeak": laterPeak, "laterDifferentValues": laterDifferent,
            "firstDifferentFrame": firstDifferent, "lastDifferentFrame": lastDifferent
        ], name: "\(ext)-\(name)-history")
    }

    // Independent demux of the same bytes with the selected library pin;
    // packet fields are not inferred from the PCM emitted by AudioDecoder.
    private func packetEvidence(_ url: URL) throws -> [String: Any] {
        var context: UnsafeMutablePointer<AVFormatContext>?
        defer { avformat_close_input(&context) }
        XCTAssertGreaterThanOrEqual(url.path.withCString { avformat_open_input(&context, $0, nil, nil) }, 0)
        let ctx = try XCTUnwrap(context)
        XCTAssertGreaterThanOrEqual(avformat_find_stream_info(ctx, nil), 0)
        XCTAssertEqual(ctx.pointee.nb_streams, 1)
        let stream = try XCTUnwrap(ctx.pointee.streams[0])
        let par = try XCTUnwrap(stream.pointee.codecpar)
        let tb = stream.pointee.time_base
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let p = try XCTUnwrap(packet)
        var count = 0
        var totalDuration: Int64 = 0
        var first: [String: Any] = [:]
        var last: [String: Any] = [:]
        var skipRecords: [[String: Any]] = []
        while true {
            let status = av_read_frame(ctx, p)
            if status == -541478725 { break }
            guard status >= 0 else { throw NSError(domain: "B10Demux", code: Int(status)) }
            var row: [String: Any] = ["pts": p.pointee.pts, "dts": p.pointee.dts, "duration": p.pointee.duration, "size": Int(p.pointee.size)]
            if let side = p.pointee.side_data {
                for i in 0..<Int(p.pointee.side_data_elems) {
                    let entry = side[i]
                    if entry.type == AV_PKT_DATA_SKIP_SAMPLES, entry.size >= 10, let data = entry.data {
                        func u32(_ offset: Int) -> UInt32 {
                            UInt32(data[offset]) | (UInt32(data[offset+1]) << 8) | (UInt32(data[offset+2]) << 16) | (UInt32(data[offset+3]) << 24)
                        }
                        row["skipSamples"] = Int(u32(0))
                        row["discardPadding"] = Int(u32(4))
                        skipRecords.append(["index": count, "skipSamples": Int(u32(0)), "discardPadding": Int(u32(4))])
                    }
                }
            }
            if count == 0 { first = row }
            last = row
            count += 1
            totalDuration += p.pointee.duration
            av_packet_unref(p)
            guard count < 1000 else { throw NSError(domain: "B10DemuxUnbounded", code: 1) }
        }
        XCTAssertGreaterThan(count, 0)
        return [
            "packets": count, "timeBaseNum": Int(tb.num), "timeBaseDen": Int(tb.den),
            "streamStart": stream.pointee.start_time, "streamDuration": stream.pointee.duration,
            "initialPadding": Int(par.pointee.initial_padding), "trailingPadding": Int(par.pointee.trailing_padding),
            "totalPacketDuration": totalDuration, "first": first, "last": last, "skipRecords": skipRecords
        ]
    }

    private func maxGap(_ frames: [Frame]) -> Int64 {
        zip(frames, frames.dropFirst()).map { abs($1.pts - $0.pts - Int64($0.count)) }.max() ?? 0
    }

    private func drain(_ decoder: AudioDecoder, channels: Int) throws -> [Frame] {
        var result: [Frame] = []
        while let sample = try decoder.readNextBuffer() {
            let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(desc)).pointee
            XCTAssertEqual(asbd.mFormatID, kAudioFormatLinearPCM)
            XCTAssertEqual(asbd.mSampleRate, 48000)
            XCTAssertEqual(Int(asbd.mChannelsPerFrame), channels)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertTrue(pts.isNumeric)
            let count = CMSampleBufferGetNumSamples(sample)
            XCTAssertGreaterThan(count, 0)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var pcm = [Float](repeating: 0, count: count * channels)
            XCTAssertEqual(CMBlockBufferGetDataLength(block), pcm.count * MemoryLayout<Float>.size)
            let status = pcm.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            XCTAssertTrue(pcm.allSatisfy { $0.isFinite })
            result.append(Frame(pts: CMTimeConvertScale(pts, timescale: 48000, method: .roundHalfAwayFromZero).value, count: count, pcm: pcm))
            guard result.count < 1000 else { throw NSError(domain: "B10Unbounded", code: 1) }
        }
        return result
    }

    private func record(_ row: [String: Any], name: String) throws {
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
