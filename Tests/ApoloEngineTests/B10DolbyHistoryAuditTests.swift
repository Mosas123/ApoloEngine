import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
@testable import ApoloEngine

/// B10.4b: demux boundaries and independent history controls for conventional Dolby.
/// No JOC, no renderer, and no claim of sample-exact seek.
final class B10DolbyHistoryAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_DOLBY_HISTORY"] == "1")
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
            let url = try XCTUnwrap(Bundle.module.url(forResource: file, withExtension: ext, subdirectory: "Fixtures/G0/B10DolbyHistory"))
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
            var byPTS: [Int64: Frame] = [:]
            for frame in reference {
                XCTAssertNil(byPTS.updateValue(frame, forKey: frame.pts), "Duplicate reference timestamp")
            }
            let demux = try packetEvidence(url)
            let edges = Array(reference.prefix(3)) + Array(reference.suffix(3))
            let gaps = zip(reference, reference.dropFirst()).enumerated().compactMap { index, pair -> [String: Int64]? in
                let delta = pair.1.pts - pair.0.pts - Int64(pair.0.count)
                return delta == 0 ? nil : ["index": Int64(index), "delta": delta, "nextPTS": pair.1.pts]
            }
            try record([
                "schema": "apolo.b10.dolbyhistory.v1", "kind": "linear",
                "file": file, "container": ext, "channels": channels,
                "buffers": reference.count, "samples": reference.reduce(0) { $0 + $1.count },
                "firstPTS": try XCTUnwrap(reference.first).pts,
                "endPTS": try XCTUnwrap(reference.last).pts + Int64(try XCTUnwrap(reference.last).count),
                "maxGapSamples": maxGap(reference), "gaps": gaps,
                "edges": edges.map { ["pts": $0.pts, "count": Int64($0.count)] },
                "demux": demux
            ], name: "\(ext)-\(file)-linear")

            // The same decoder has reached EOF before each reused seek.
            for (index, target) in [0.0, 0.517, 3.217].enumerated() {
                let targetPTS = Int64((target * 48000).rounded())
                let expected = reference.filter { $0.pts >= targetPTS }
                for arm in ["reused", "freshSeek", "preroll", "fromStart"] {
                    let decoder = arm == "reused" ? linear : AudioDecoder()
                    defer { if arm != "reused" { decoder.close() } }
                    if arm != "reused" {
                        decoder.limiterEnabled = false
                        try decoder.open(url: url, httpHeaders: [:])
                    }
                    let start = DispatchTime.now().uptimeNanoseconds
                    let requested = arm == "preroll" ? max(-0.032, target - 0.512) : target
                    do {
                        if arm != "fromStart" {
                            // Resolve the initial conventional EAC3 mode for new decoders.
                            if arm != "reused" { _ = try XCTUnwrap(decoder.readNextBuffer()) }
                            try decoder.seek(to: requested)
                        }
                    } catch {
                        try record([
                            "schema": "apolo.b10.dolbyhistory.v1", "kind": "seek",
                            "file": file, "container": ext, "channels": channels,
                            "index": index, "arm": arm, "targetPTS": targetPTS,
                            "requested": requested, "seekOK": false, "error": String(describing: error)
                        ], name: "\(ext)-\(file)-\(index)-\(arm)")
                        continue
                    }
                    let full = try drain(decoder, channels: channels)
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    let actual = full.filter { $0.pts >= targetPTS }
                    var matched = 0
                    var unmatched = 0
                    var compared = 0
                    var exact = 0
                    var maxError = Array(repeating: 0.0, count: channels)
                    var sumSquares = Array(repeating: 0.0, count: channels)
                    var frameCounts = Array(repeating: 0, count: channels)
                    var firstMax = 0.0
                    var lastDifferentPTS: Int64 = -1
                    var differingBuffers = 0
                    var peakFirstFour: [Double] = []
                    for (i, frame) in actual.enumerated() {
                        guard let ref = byPTS[frame.pts], ref.count == frame.count else {
                            unmatched += 1
                            continue
                        }
                        matched += 1
                        // Identical exclusion for every arm, even if ramp has
                        // already elapsed. This is a conservative comparison.
                        let skip = i == 0 ? min(144, frame.count) * channels : 0
                        var peak = 0.0
                        for n in skip..<frame.pcm.count {
                            let error = abs(Double(frame.pcm[n]) - Double(ref.pcm[n]))
                            let channel = n % channels
                            maxError[channel] = max(maxError[channel], error)
                            sumSquares[channel] += error * error
                            frameCounts[channel] += 1
                            compared += 1
                            if error == 0 { exact += 1 }
                            peak = max(peak, error)
                        }
                        if i == 0 { firstMax = peak }
                        if i < 4 { peakFirstFour.append(peak) }
                        if peak > 0 { differingBuffers += 1; lastDifferentPTS = frame.pts }
                    }
                    let rms = (0..<channels).map { c in
                        frameCounts[c] > 0 ? sqrt(sumSquares[c] / Double(frameCounts[c])) : 0
                    }
                    try record([
                        "schema": "apolo.b10.dolbyhistory.v1", "kind": "seek",
                        "file": file, "container": ext, "channels": channels,
                        "index": index, "arm": arm, "targetPTS": targetPTS,
                        "requested": requested, "seekOK": true, "elapsedMs": elapsedMs,
                        "rawFirstPTS": full.first?.pts ?? -1,
                        "discardedBuffers": full.count - actual.count,
                        "firstPTS": actual.first?.pts ?? -1, "expectedFirstPTS": expected.first?.pts ?? -1,
                        "endPTS": actual.last.map { $0.pts + Int64($0.count) } ?? -1,
                        "expectedEndPTS": expected.last.map { $0.pts + Int64($0.count) } ?? -1,
                        "buffers": actual.count, "expectedBuffers": expected.count,
                        "samples": actual.reduce(0) { $0 + $1.count },
                        "expectedSamples": expected.reduce(0) { $0 + $1.count },
                        "matchedBuffers": matched, "unmatchedBuffers": unmatched,
                        "maxGapSamples": maxGap(actual), "comparedValues": compared,
                        "exactValues": exact, "maxErrorByChannel": maxError,
                        "rmsByChannel": rms, "firstMaxAfterRamp": firstMax,
                        "peakFirstFour": peakFirstFour, "differingBuffers": differingBuffers,
                        "lastDifferentPTS": lastDifferentPTS,
                        "exactTimeline": actual.map { $0.pts } == expected.map { $0.pts } && actual.map { $0.count } == expected.map { $0.count }
                    ], name: "\(ext)-\(file)-\(index)-\(arm)")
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
