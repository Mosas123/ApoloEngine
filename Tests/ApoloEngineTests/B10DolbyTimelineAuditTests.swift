import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
@testable import ApoloEngine

/// B10.4c: guarded offline timeline projection and expanded history controls.
/// No JOC, no renderer, and no claim of sample-exact seek.
final class B10DolbyTimelineAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_DOLBY_TIMELINE"] == "1")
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
            let url = try XCTUnwrap(Bundle.module.url(forResource: file, withExtension: ext, subdirectory: "Fixtures/G0/B10DolbyTimeline"))
            let stream = try XCTUnwrap(try MediaProbe.probe(url: url).audioTracks.first)
            XCTAssertEqual(stream.codec, codec)
            XCTAssertEqual(stream.channels, channels)
            XCTAssertEqual(stream.sampleRate, 48000)
            XCTAssertFalse(stream.isAtmos)

            let linear = AudioDecoder()
            defer { linear.close() }
            linear.limiterEnabled = false
            try linear.open(url: url, httpHeaders: [:])
            let reference = try drain(linear, channels: channels)
            XCTAssertFalse(reference.isEmpty)
            let demux = try packetEvidence(url)
            let first = try XCTUnwrap(demux["first"] as? [String: Any])
            let last = try XCTUnwrap(demux["last"] as? [String: Any])
            let skip = try XCTUnwrap(first["skipSamples"] as? Int)
            let discard = last["discardPadding"] as? Int ?? 0
            let packetCount = try XCTUnwrap(demux["packets"] as? Int)
            let rawCount = reference.reduce(0) { $0 + $1.count }
            let duration: Int
            if ext == "mp4" {
                // Only this controlled zero-start 48k stream-duration case.
                XCTAssertEqual(demux["streamStart"] as? Int64, 0)
                XCTAssertEqual(demux["timeBaseNum"] as? Int, 1)
                XCTAssertEqual(demux["timeBaseDen"] as? Int, 48000)
                duration = Int(try XCTUnwrap(demux["streamDuration"] as? Int64))
            } else {
                // MKV has no stream duration here; explicit discard is
                // already reflected in decoded frame counts.
                duration = packetCount * 1536 - skip - discard
            }
            XCTAssertEqual(rawCount, packetCount * 1536 - skip - discard)
            XCTAssertEqual(reference.first?.count, 1536 - skip)
            XCTAssertEqual(reference.last?.count, 1536 - discard)
            XCTAssertEqual(duration, 480000) // fixture oracle, not model input
            let gaps = zip(reference, reference.dropFirst()).map { $1.pts - $0.pts - Int64($0.count) }
            XCTAssertEqual(gaps.first, Int64(skip))
            XCTAssertTrue(gaps.dropFirst().allSatisfy { $0 == 0 })
            let trimmed = rawCount - duration
            XCTAssertTrue(trimmed >= 0 && trimmed < 1536)
            XCTAssertTrue(trimmed < (reference.last?.count ?? 0))

            // Offline model, not a runtime patch: preserve all valid PCM,
            // normalize to a zero-based sample cursor and bound the tail.
            var projected: [Frame] = []
            var rawToProjected: [Int64: Frame] = [:]
            var cursor = 0
            for frame in reference {
                let keep = min(frame.count, duration - cursor)
                if keep <= 0 { break }
                let f = Frame(pts: Int64(cursor), count: keep, pcm: Array(frame.pcm.prefix(keep * channels)))
                projected.append(f)
                XCTAssertNil(rawToProjected.updateValue(f, forKey: frame.pts))
                cursor += keep
            }
            let rawPCM = reference.flatMap { $0.pcm }
            let oracle = Array(rawPCM.prefix(duration * channels))
            XCTAssertEqual(cursor, duration)
            XCTAssertEqual(projected.flatMap { $0.pcm }, oracle)
            XCTAssertEqual(maxGap(projected), 0)
            XCTAssertEqual(projected.first?.pts, 0)
            XCTAssertEqual(projected.last.map { $0.pts + Int64($0.count) }, Int64(duration))
            try record([
                "schema": "apolo.b10.dolbytimeline.v1", "kind": "linear",
                "container": ext, "file": file, "channels": channels,
                "rawSamples": rawCount, "effectiveSamples": duration,
                "tailTrimmed": trimmed, "initialSkipAlreadyApplied": skip,
                "finalDiscardAlreadyApplied": discard, "rawGap": maxGap(reference),
                "projectedGap": maxGap(projected), "firstPTS": 0, "endPTS": cursor,
                "durationSource": ext == "mp4" ? "stream" : "packetCountAndDiscard",
                "pcmPrefixExact": true, "demux": demux
            ], name: "\(ext)-\(file)-linear")

            let targets = [0, 1, 1279, 1280, 24816, 154416, 479999, 480000, 480001]
            for target in targets {
                let clipped = projected.compactMap { f -> Frame? in
                    let offset = max(0, target - Int(f.pts))
                    guard offset < f.count else { return nil }
                    return Frame(pts: f.pts + Int64(offset), count: f.count - offset,
                                 pcm: Array(f.pcm.dropFirst(offset * channels)))
                }
                let expected = Array(oracle.dropFirst(min(target, duration) * channels))
                XCTAssertEqual(clipped.flatMap { $0.pcm }, expected)
                XCTAssertEqual(maxGap(clipped), 0)
                XCTAssertEqual(clipped.reduce(0) { $0 + $1.count }, max(0, duration - target))
                XCTAssertEqual(clipped.first?.pts ?? -1, target < duration ? Int64(target) : -1)
                try record([
                    "schema": "apolo.b10.dolbytimeline.v1", "kind": "projection",
                    "container": ext, "file": file, "channels": channels,
                    "target": target, "samples": max(0, duration - target),
                    "firstPTS": clipped.first?.pts ?? -1, "gap": maxGap(clipped),
                    "exactValues": expected.count
                ], name: "\(ext)-\(file)-projection-\(target)")
            }

            for target in [0, 24816, 154416] {
                for arm in ["negativeStart", "preroll1024", "freshLinear"] {
                    let d = AudioDecoder()
                    defer { d.close() }
                    d.limiterEnabled = false
                    try d.open(url: url, httpHeaders: [:])
                    let requested = arm == "negativeStart" ? -0.032 : max(-0.032, Double(target) / 48000 - 1.024)
                    if arm != "freshLinear" {
                        _ = try XCTUnwrap(d.readNextBuffer())
                        do { try d.seek(to: requested) }
                        catch {
                            try record([
                                "schema": "apolo.b10.dolbytimeline.v1", "kind": "history",
                                "container": ext, "file": file, "channels": channels,
                                "target": target, "arm": arm, "seekOK": false,
                                "error": String(describing: error)
                            ], name: "\(ext)-\(file)-\(target)-\(arm)")
                            continue
                        }
                    }
                    let full = try drain(d, channels: channels)
                    var compared = 0
                    var exact = 0
                    var unmatched = 0
                    var peak = 0.0
                    var actualSamples = 0
                    var firstPTS: Int64 = -1
                    for f in full {
                        guard let p = rawToProjected[f.pts], f.count >= p.count else {
                            unmatched += 1; continue
                        }
                        let offset = max(0, target - Int(p.pts))
                        if offset >= p.count { continue }
                        if firstPTS == -1 { firstPTS = p.pts + Int64(offset) }
                        actualSamples += p.count - offset
                        // Exclude up to 144 samples of the suffix uniformly.
                        let begin = max(offset, target + 144 - Int(p.pts))
                        if begin >= p.count { continue }
                        for k in (begin * channels)..<(p.count * channels) {
                            let error = abs(Double(f.pcm[k]) - Double(p.pcm[k]))
                            compared += 1
                            if error == 0 { exact += 1 }
                            peak = max(peak, error)
                        }
                    }
                    let complete = actualSamples == duration - target && firstPTS == Int64(target) && unmatched == 0
                    if arm == "freshLinear" {
                        XCTAssertTrue(complete)
                        XCTAssertEqual(exact, compared)
                        XCTAssertGreaterThan(compared, 0)
                    }
                    try record([
                        "schema": "apolo.b10.dolbytimeline.v1", "kind": "history",
                        "container": ext, "file": file, "channels": channels,
                        "target": target, "arm": arm, "seekOK": true,
                        "requested": requested, "rawFirstPTS": full.first?.pts ?? -1,
                        "firstPTS": firstPTS, "samples": actualSamples,
                        "complete": complete, "unmatched": unmatched,
                        "comparedValues": compared, "exactValues": exact, "maxError": peak
                    ], name: "\(ext)-\(file)-\(target)-\(arm)")
                }
            }
        }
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
