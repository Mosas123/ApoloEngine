import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
@testable import ApoloEngine

/// B10.4e: source provenance and PCM interval alignment, with fresh linear control.
/// No JOC, no renderer, and no claim of sample-exact seek.
final class B10DolbyOriginAlignmentAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_DOLBY_ORIGIN"] == "1")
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
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/G0/B10DolbyOriginAlignment"))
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
            "schema": "apolo.b10.dolbyorigin.v1", "kind": "linear",
            "container": ext, "file": file, "length": length, "channels": channels,
            "rawSamples": raw, "declared": declared ?? -1, "accepted": effective != nil,
            "effectiveSamples": policyCount, "matchesSourceLength": policyCount == length,
            "trimmed": raw - policyCount, "skip": skip, "discard": discard,
            "rawGap": maxGap(reference), "projectedGap": maxGap(projected),
            "firstPTS": projected.first?.pts ?? -1, "endPTS": projected.last.map { $0.pts + Int64($0.count) } ?? -1,
            "rejected": rejected, "demux": demux
        ], name: "\(ext)-\(name)-linear")

        for arm in ["freshLinear", "negativeStart", "zeroStart"] {
            let d = AudioDecoder()
            defer { d.close() }
            d.limiterEnabled = false
            try d.open(url: url, httpHeaders: [:])
            if arm != "freshLinear" {
                _ = try XCTUnwrap(d.readNextBuffer())
                try d.seek(to: arm == "negativeStart" ? -0.032 : 0)
            }
            let actual = try drain(d, channels: channels)
            let ordered = nonoverlapping(reference) && nonoverlapping(actual)
            var first = Stats()
            var later = Stats()
            var i = 0, j = 0, actualCursor = 0
            // Compare timestamp intersections, not whole-buffer identity.
            // Gaps and non-overlap are recorded, never filled with zeros.
            if ordered {
                while i < reference.count && j < actual.count {
                    let r = reference[i], q = actual[j]
                    let rEnd = r.pts + Int64(r.count), qEnd = q.pts + Int64(q.count)
                    let lo = max(r.pts, q.pts), hi = min(rEnd, qEnd)
                    if lo < hi {
                        for tick in lo..<hi {
                            let ri = Int(tick - r.pts) * channels
                            let qi = Int(tick - q.pts) * channels
                            for c in 0..<channels {
                                let error = abs(Double(r.pcm[ri+c]) - Double(q.pcm[qi+c]))
                                if actualCursor + Int(tick - q.pts) < 144 { first.add(error) }
                                else { later.add(error) }
                            }
                        }
                    }
                    if rEnd <= qEnd { i += 1 }
                    if qEnd <= rEnd { actualCursor += q.count; j += 1 }
                }
            }
            let actualPCM = actual.flatMap { $0.pcm }
            var ordinalFirst = Stats(), ordinalLater = Stats()
            // Ordinal comparison is a separate hypothesis, not proof of alignment.
            if actualPCM.count == pcm.count {
                for k in pcm.indices {
                    let error = abs(Double(pcm[k]) - Double(actualPCM[k]))
                    if k / channels < 144 { ordinalFirst.add(error) }
                    else { ordinalLater.add(error) }
                }
            }
            let compared = first.compared + later.compared
            let actualSamples = actual.reduce(0) { $0 + $1.count }
            if arm == "freshLinear" {
                XCTAssertTrue(ordered)
                XCTAssertEqual(compared, pcm.count)
                XCTAssertEqual(first.different + later.different, 0)
                XCTAssertEqual(ordinalFirst.compared + ordinalLater.compared, pcm.count)
                XCTAssertEqual(ordinalFirst.different + ordinalLater.different, 0)
                XCTAssertGreaterThan(compared, 0)
            }
            try record([
                "schema": "apolo.b10.dolbyorigin.v1", "kind": arm,
                "container": ext, "file": file, "length": length, "channels": channels,
                "ordered": ordered, "referenceSamples": raw, "actualSamples": actualSamples,
                "referenceFrames": reference.map { ["pts": $0.pts, "count": Int64($0.count)] },
                "actualFrames": actual.map { ["pts": $0.pts, "count": Int64($0.count)] },
                "referenceUnmatchedSamples": raw - compared / channels,
                "actualUnmatchedSamples": actualSamples - compared / channels,
                "timestampFirst": first.json, "timestampLater": later.json,
                "ordinalFirst": ordinalFirst.json, "ordinalLater": ordinalLater.json
            ], name: "\(ext)-\(name)-\(arm)")
        }
    }

    private struct Stats {
        var compared = 0
        var different = 0
        var peak = 0.0
        mutating func add(_ error: Double) {
            compared += 1
            if error != 0 { different += 1 }
            peak = max(peak, error)
        }
        var json: [String: Any] {
            ["compared": compared, "different": different, "peak": compared > 0 ? (peak as Any) : NSNull()]
        }
    }

    private func nonoverlapping(_ frames: [Frame]) -> Bool {
        !frames.isEmpty && zip(frames, frames.dropFirst()).allSatisfy { $0.pts + Int64($0.count) <= $1.pts }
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
