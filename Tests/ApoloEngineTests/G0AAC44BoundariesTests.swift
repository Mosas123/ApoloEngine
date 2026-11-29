import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
@testable import ApoloEngine

final class G0AAC44BoundariesTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_AAC44_BOUNDARIES_ORACLE"] == "1")
    }
#if G0_AAC44_BOUNDARIES_ORACLE
    private var rate=48000
    private var channels=2
    private func pcm(_ b:CMSampleBuffer) throws -> [Float] {
        let desc=try XCTUnwrap(CMSampleBufferGetFormatDescription(b))
        let asbd=try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(desc)).pointee
        try require(asbd.mSampleRate==Double(rate) && asbd.mChannelsPerFrame==UInt32(channels) && asbd.mBitsPerChannel==32 && asbd.mFormatID==kAudioFormatLinearPCM && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,"output sample rate, channel count or Float32 format")
        let block=try XCTUnwrap(CMSampleBufferGetDataBuffer(b))
        let n=CMSampleBufferGetNumSamples(b)*channels
        guard n>0, CMBlockBufferGetDataLength(block)==n*4 else { throw NSError(domain:"G0LosslessPCM",code:1) }
        var values=[Float](repeating:0,count:n)
        let status=values.withUnsafeMutableBytes{CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:$0.count,destination:$0.baseAddress!)}
        XCTAssertEqual(status,kCMBlockBufferNoErr)
        return values
    }
    private func require(_ condition:Bool,_ message:String) throws {
        guard condition else { XCTFail(message); throw NSError(domain:"G0Lossless",code:1) }
    }
    private func configured() -> AudioDecoder {
        let d=AudioDecoder()
        d.limiterEnabled=false
        d.processingSettings = .flat
        return d
    }
    private func tick(_ b:CMSampleBuffer)->Int? {
        let p=CMSampleBufferGetPresentationTimeStamp(b).seconds*Double(rate)
        guard p.isFinite, abs(p)<Double(Int32.max) else {return nil}
        let rounded=Int(p.rounded())
        guard CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(b),CMTime(value:Int64(rounded),timescale:Int32(rate)))==0 else{return nil}
        return rounded
    }
    private func inspect(_ d:AudioDecoder,_ ref:[Float],_ timeline:[Int],_ target:Int,_ ordinal:Int,_ certifiedMap:Bool,_ fromStart:Bool,_ tagged:Bool,_ autonomous:Bool,_ effectiveEnd:Int?,_ requireProjection:Bool) throws {
        let targetPTS:Int
        if autonomous {
            targetPTS=Int(try XCTUnwrap(d.g0DecodedMap?.rawPTS(Int64(target))))
        } else {targetPTS=timeline[target]}
        let before=d.g0TimelineUnsupported
        let start=DispatchTime.now().uptimeNanoseconds
        do {if fromStart {try d.g0ArmFromStart(target:Int64(targetPTS))} else if autonomous {try d.g0SeekDecodedOrdinal(Int64(target))} else {try d.seek(to:Double(targetPTS)/Double(rate))}}
        catch {print("G0_4B10777_OBSERVATION ordinal=\(ordinal) target=\(target) status=seekError exact=false");return}
        let mapTargetMatch=targetPTS==timeline[target]
        var frames=0,compared=0,mismatch=0,ptsErrors=0,rampMismatch=0,deliveryMismatch=0,counterMismatch=0,buffers=0
        var projectedFrames=0,projectedCompared=0,projectedMismatch=0,projectedPTSErrors=0,projectedDeliveryMismatch=0
        var firstPTS:Int?=nil,lastEnd:Int?=nil,firstNanos:UInt64=0
        var status="ok"
        let fade=Int((Double(rate)*0.003).rounded())
        for k in 0..<8 {
            let b:CMSampleBuffer
            do {guard let x=try d.readNextBuffer() else {status="eof";break};b=x}
            catch {status="readError";break}
            if k==0 {firstNanos=DispatchTime.now().uptimeNanoseconds-start}
            let x=try pcm(b),p=try XCTUnwrap(tick(b)),n=x.count/channels
            try require(x.allSatisfy{$0.isFinite},"nonfinite PCM")
            if firstPTS==nil {firstPTS=p}
            if target+frames+n>timeline.count || p != timeline[target+frames] || p+n-1 != timeline[target+frames+n-1] {ptsErrors+=1}
            lastEnd=p+n
            if k<d.g0RampRecords.count {
                let r=d.g0RampRecords[k]
                try require(r.pre.count==x.count && r.post.count==x.count && r.ticks==Int64(p),"capture correspondence")
                if r.fade != fade || r.before != min(frames,fade) || r.after != min(frames+n,fade) {counterMismatch+=1}
                if target+frames+n<=ref.count/channels {
                    for i in x.indices {
                        if r.pre[i].bitPattern != ref[(target+frames)*channels+i].bitPattern {mismatch+=1}
                    }
                    compared+=x.count
                }
                // Offline projection of actual captured PCM; never pass end to decoder.
                if let end=effectiveEnd {
                    let keep=max(0,min(n,end-target-frames))
                    if keep>0 {
                        if target+frames+keep>end || p != timeline[target+frames] ||
                            p+keep-1 != timeline[target+frames+keep-1] {projectedPTSErrors+=1}
                        for i in 0..<(keep*channels) {
                            if r.pre[i].bitPattern != ref[(target+frames)*channels+i].bitPattern {projectedMismatch+=1}
                            if x[i].bitPattern != r.post[i].bitPattern {projectedDeliveryMismatch+=1}
                        }
                    }
                    projectedFrames+=keep;projectedCompared+=keep*channels
                }
                for f in 0..<n {
                    let gain=frames+f<fade ? Float(frames+f+1)/Float(fade):1
                    for c in 0..<channels {
                        let i=f*channels+c
                        let expected=frames+f<fade ? r.pre[i]*gain:r.pre[i]
                        if expected.bitPattern != r.post[i].bitPattern {rampMismatch+=1}
                        if x[i].bitPattern != r.post[i].bitPattern {deliveryMismatch+=1}
                    }
                }
            }
            frames+=n;buffers+=1
        }
        let unsupported=d.g0TimelineUnsupported-before
        let cursorAligned=lastEnd.map{Int64($0)==d.g0TimelineCursor} ?? false
        let fullCapture=d.g0RampRecords.count==buffers
        let rawExact=mapTargetMatch && (tagged ? d.g0TimelineEligible:d.g0RawEligible) && unsupported==0 && status != "readError" && buffers>0 && fullCapture && firstPTS==targetPTS && ptsErrors==0 && compared==frames*channels && mismatch==0 && cursorAligned
        if let end=effectiveEnd {
            let remaining=max(0,end-target)
            let expected=min(frames,remaining)
            let outside=target>=end
            let reachesEnd=outside || target+projectedFrames==end
            let projectedExact=mapTargetMatch && d.g0RawEligible && status != "readError" && unsupported==0 &&
                fullCapture && buffers>0 && cursorAligned && projectedFrames==expected &&
                projectedCompared==projectedFrames*channels && projectedMismatch==0 &&
                projectedPTSErrors==0 && projectedDeliveryMismatch==0
            try require(projectedFrames==expected && (!outside || projectedFrames==0),"projection count")
            if target==end-1 {try require(projectedFrames==1 && reachesEnd,"last effective sample")}
            if outside {try require(reachesEnd && projectedCompared==0,"outside effective domain")}
            if requireProjection {try require(rawExact && projectedExact,"full-history PCM projection regression")}
            print("G0_4B10777_PROJECTION ordinal=\(ordinal) target=\(target) effectiveEnd=\(end) rawFrames=\(frames) kept=\(projectedFrames) removed=\(frames-projectedFrames) compared=\(projectedCompared) mismatch=\(projectedMismatch) ptsErrors=\(projectedPTSErrors) deliveryMismatch=\(projectedDeliveryMismatch) outside=\(outside) reachesEnd=\(reachesEnd) projectedExact=\(projectedExact)")
        }
        let exact=certifiedMap && rawExact
        let endExact=exact && status=="eof" && target+frames==ref.count/channels
        try require(rampMismatch==0 && deliveryMismatch==0 && counterMismatch==0,"ramp/PCM delivery")
        print("G0_4B10777_OBSERVATION ordinal=\(ordinal) target=\(target) targetPTS=\(targetPTS) mapTargetMatch=\(mapTargetMatch) status=\(status) buffers=\(buffers) captures=\(d.g0RampRecords.count) frames=\(frames) firstPTS=\(firstPTS ?? Int.min) compared=\(compared) mismatch=\(mismatch) ptsErrors=\(ptsErrors) rampMismatch=\(rampMismatch) deliveryMismatch=\(deliveryMismatch) unsupported=\(unsupported) eligible=\(d.g0TimelineEligible) rawEligible=\(d.g0RawEligible) coordinate=\(tagged ? "audible":"decoded") cursorAligned=\(cursorAligned) rawExact=\(rawExact) exact=\(exact) endExact=\(endExact) firstNanos=\(firstNanos) packets=\(d.g0WorkPackets) discarded=\(d.g0WorkDiscarded)")
    }
    private func verifyRuntimeLimit(url: URL, end: Int, reference: [Float], mode: String) throws {
        let linear = configured()
        defer { linear.close() }
        try linear.open(url: url, httpHeaders: [:])
        linear.g0ExperimentalEnd = Int64(end)
        var emitted = 0
        while let buffer = try linear.readNextBuffer() {
            let values = try pcm(buffer)
            let frames = values.count / channels
            try require(tick(buffer) == emitted && emitted + frames <= end, "runtime linear PTS or count")
            let expected = reference[(emitted * channels)..<((emitted + frames) * channels)]
            try require(zip(values, expected).allSatisfy { $0.0.bitPattern == $0.1.bitPattern }, "runtime linear PCM")
            emitted += frames
        }
        try require(emitted == end && linear.g0TimelineCursor == Int64(end) &&
                    linear.g0TimelineUnsupported == 0, "runtime linear EOF")
        print("G0_4B10778_LINEAR frames=\(emitted) end=\(end)")

        guard mode == "freshAll" || mode == "fromStart" else { return }
        for target in [end - 1, end, end + 1] {
            let decoder = configured()
            defer { decoder.close() }
            try decoder.open(url: url, httpHeaders: [:])
            decoder.g0ExperimentalEnd = Int64(end)
            if mode == "freshAll" {
                _ = try XCTUnwrap(decoder.readNextBuffer())
                try decoder.g0SeekDecodedOrdinal(Int64(target))
            } else {
                try decoder.g0ArmFromStart(target: Int64(target))
            }
            let first = try decoder.readNextBuffer()
            if target < end {
                let buffer = try XCTUnwrap(first)
                let record = try XCTUnwrap(decoder.g0RampRecords.first)
                let values = try pcm(buffer)
                let expected = reference[(target * channels)..<(end * channels)]
                let gain = 1 / Float(Int((Double(rate) * 0.003).rounded()))
                try require(tick(buffer) == target && values.count == channels &&
                            decoder.g0TimelineCursor == Int64(end), "runtime last sample count or PTS")
                try require(record.pre.map { $0.bitPattern } == expected.map { $0.bitPattern } &&
                            values.map { $0.bitPattern } == expected.map { ($0 * gain).bitPattern },
                            "runtime last sample before and after ramp")
            } else {
                try require(first == nil && decoder.g0RampRecords.isEmpty, "runtime PCM beyond EOF")
            }
            let eof = try decoder.readNextBuffer()
            try require(eof == nil && decoder.g0TimelineUnsupported == 0, "runtime EOF stability")
            print("G0_4B10778_LIMIT target=\(target) end=\(end) frames=\(target < end ? 1 : 0)")
        }
    }

    private final class RendererEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []

        func add(_ value: String) {
            lock.lock()
            defer { lock.unlock() }
            values.append(value)
        }

        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private func verifyRenderer(url: URL, limit: Int?, timeline: [Int]) throws {
        let next = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(url.pathExtension)
        try FileManager.default.copyItem(at: url, to: next)
        defer { try? FileManager.default.removeItem(at: next) }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        defer { try? session.setActive(false) }

        let events = RendererEvents()
        let finished = expectation(description: "renderer publishes terminal state")
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            if event.hasPrefix("g0.lossy.") { events.add(event) }
        }
        let host = LibavcodecAudioHost(
            onState: { state, epoch in
                if state == .finished {
                    events.add("finished \(epoch)")
                    finished.fulfill()
                }
                if case .failed(let detail) = state { events.add("failed \(detail)") }
            },
            onTime: { _, _ in },
            onTrackChange: { track, epoch in
                events.add(track.url == next && epoch == 1 ? "switched" : "unexpected switch")
            },
            diagnostics: diagnostics
        )
        defer { host.stop() }
        host.g0LossyEffectiveEnd = limit.map { Int64($0) }
        host.load(url: url, httpHeaders: [:], epoch: 1)
        host.enqueueNext(ApoloTrack(url: next))
        try require(XCTWaiter.wait(for: [finished], timeout: 30) == .completed, "renderer did not finish")

        // Observe duplicate terminal callbacks beyond one finish scheduling interval.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let snapshot = events.snapshot()
        try require(snapshot.filter { $0 == "switched" }.count == 1 &&
                    snapshot.filter { $0 == "finished 1" }.count == 1 &&
                    !snapshot.contains { $0.hasPrefix("failed ") || $0 == "unexpected switch" },
                    "unexpected renderer transition or terminal state")
        let switchIndex = try XCTUnwrap(snapshot.firstIndex(of: "switched"))
        let firstTrack = snapshot[..<switchIndex].filter { $0.hasPrefix("g0.lossy.enqueue ") }
        let secondTrack = snapshot[(switchIndex + 1)...].filter { $0.hasPrefix("g0.lossy.enqueue ") }
        let last = try XCTUnwrap(firstTrack.last).split(separator: " ")
        let nextFirst = try XCTUnwrap(secondTrack.first).split(separator: " ")
        let nextLast = try XCTUnwrap(secondTrack.last).split(separator: " ")
        let tailPTS = try XCTUnwrap(Double(last[1]))
        let tailFrames = try XCTUnwrap(Int(last[2]))
        let firstEnd = try XCTUnwrap(Double(last[3]))
        let nextStart = try XCTUnwrap(Double(nextFirst[1]))
        let nextEnd = try XCTUnwrap(Double(nextLast[3]))
        let frameScale = Double(rate)
        let validEnd = try limit ?? (XCTUnwrap(timeline.last) + 1)
        try require(abs(tailPTS * frameScale + Double(tailFrames) - Double(validEnd)) < 0.01,
                    "renderer first track final sample PTS")
        let expectedNextStart = CMTime(seconds: firstEnd, preferredTimescale: 600).seconds
            + Double(try XCTUnwrap(timeline.first)) / frameScale
        let expectedDuration = Double(validEnd - (try XCTUnwrap(timeline.first))) / frameScale
        try require(abs((nextEnd - nextStart) - expectedDuration) < 0.01 / frameScale,
                    "renderer second track final sample PTS")
        let finishLine = try XCTUnwrap(snapshot.last { $0.hasPrefix("g0.lossy.finish ") })
        let finishClock = try XCTUnwrap(Double(finishLine.split(separator: " ")[1]))
        try require(finishClock >= nextEnd, "terminal event before final buffer end")
        print("G0_LOSSY_RENDERER_RESULT switches=1 finishes=1 tailFrames=\(tailFrames) firstEnd=\(firstEnd) nextStart=\(nextStart) expectedNextStart=\(expectedNextStart) transitionDelta=\(nextStart-firstEnd) finalEnd=\(nextEnd) finishClock=\(finishClock)")
    }

    private func verifyHTTPSeek(file: URL, data: Data) throws {
        let targets = [rate * 6, rate, rate * 7, rate * 3]
        func open(_ url: URL) throws -> AudioDecoder {
            let decoder = configured()
            try decoder.open(url: url, httpHeaders: [:])
            _ = try XCTUnwrap(decoder.readNextBuffer())
            _ = try XCTUnwrap(decoder.g0DecodedMap)
            return decoder
        }

        for range in [true, false] {
            let local = try open(file)
            defer { local.close() }
            let endpoint = G0R15EndpointState()
            // Short valid 206s ensure the compressed fixtures cross cache windows.
            endpoint.configure(payload: data, range: range, responseLimit: 16 * 1024)
            let server = try G0R15LoopbackServer(endpoint: endpoint, path: "fixture." + file.pathExtension)
            defer { server.stop() }
            let remote = try open(server.url)
            defer { remote.close() }
            try require(local.g0DecodedMap == remote.g0DecodedMap, "HTTP initial timeline differs")
            let requestsBefore = endpoint.snapshot().count
            for target in targets {
                try local.g0SeekDecodedOrdinal(Int64(target))
                try remote.g0SeekDecodedOrdinal(Int64(target))
                for _ in 0..<4 {
                    let a = try XCTUnwrap(local.readNextBuffer())
                    let b = try XCTUnwrap(remote.readNextBuffer())
                    let first = try pcm(a)
                    let second = try pcm(b)
                    try require(tick(a) != nil && tick(a) == tick(b) && first.count == second.count,
                                "HTTP seek PTS or sample count differs")
                    try require(zip(first, second).allSatisfy { $0.0.bitPattern == $0.1.bitPattern },
                                "HTTP seek PCM differs from local control")
                }
                try require(local.g0TimelineCursor == remote.g0TimelineCursor &&
                            local.g0TimelineUnsupported == remote.g0TimelineUnsupported,
                            "HTTP seek cursor or eligibility differs")
            }
            let requests = endpoint.snapshot()
            try require(!requests.isEmpty && requests.allSatisfy { $0.status == (range ? 206 : 200) },
                        "unexpected HTTP transport response")
            if range {
                try require(requests.contains { $0.requestStart > 0 }, "no nonzero HTTP range")
            } else {
                try require(requests.count == 1 && requests[0].bytes == data.count,
                            "HTTP 200 fallback did not reuse full body")
            }
            let seekRequests = requests.dropFirst(requestsBefore).filter { $0.requestStart > 0 }.count
            print("G0_HTTP_SEEK_RESULT status=\(range ? 206 : 200) seeks=\(targets.count) buffers=\(targets.count * 4) requests=\(requests.count) nonzeroAfterOpen=\(seekRequests)")
        }
    }

    private func verifySeekProtection(file: URL) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        defer { try? session.setActive(false) }

        let events = RendererEvents()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            if event.hasPrefix("renderer.seek ") || event.hasPrefix("renderer.firstPCM ") {
                events.add(event)
            }
        }
        let host = LibavcodecAudioHost(
            onState: { state, epoch in
                if epoch == 41 && state == .paused { events.add("paused") }
                if state == .finished { events.add("finished \(epoch)") }
                if case .failed(let detail) = state { events.add("failed \(epoch) \(detail)") }
            },
            onTime: { _, _ in },
            onTrackChange: { _, epoch in events.add("switched \(epoch)") },
            diagnostics: diagnostics
        )
        defer { host.stop() }

        func waitFor(_ condition: () -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            return condition()
        }

        host.load(url: file, httpHeaders: [:], epoch: 41)
        try require(waitFor { host.currentTime > 0.1 }, "seek protection initial clock")
        host.pause()
        try require(waitFor { events.snapshot().contains("paused") }, "seek protection pause")

        // Submit back-to-back commands before polling the renderer.
        host.seek(to: 7.75)
        host.seek(to: 2)
        host.seek(to: 4)
        try require(waitFor {
            events.snapshot().contains {
                guard $0.hasPrefix("renderer.firstPCM epoch=41 "), $0.contains("wantsPlay=false"),
                      let field = $0.split(separator: " ").first(where: { $0.hasPrefix("pts=") }),
                      let pts = Double(field.dropFirst(4)) else { return false }
                return abs(pts - 4) < 0.15
            } && abs(host.currentTime - 4) < 0.15
        }, "last seek did not settle while paused")
        let pausedClock = host.currentTime
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let stillPaused = abs(host.currentTime - pausedClock) < 0.05
        try require(stillPaused, "seek advanced paused clock")

        host.play()
        try require(waitFor { host.currentTime >= pausedClock + 0.15 }, "seek did not resume")
        host.load(url: file, httpHeaders: [:], epoch: 42)
        try require(waitFor {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=42 ") }
        }, "replacement source did not prime")
        let snapshot = events.snapshot()
        let wantsPause = snapshot.filter { $0.hasPrefix("renderer.seek epoch=41 ") }
        try require(wantsPause.count == 3 && wantsPause.allSatisfy { $0.contains("wantsPlay=false") },
                    "seek lost paused intent")
        try require(!snapshot.contains { $0.hasPrefix("finished ") || $0.hasPrefix("failed ") ||
                                      $0.hasPrefix("switched ") }, "unexpected stale or terminal callback")
        print("G0_SEEK_PROTECTION_RESULT seeks=3 paused=true resumed=true replacementEpoch=42")
    }

    private func run(_ key:String,_ profile:String) throws {
        let scenario=key+profile
        let env=ProcessInfo.processInfo.environment
        let mode=env["APOLO_G0_AAC44_BOUNDARIES_MODE"] ?? ""
        try require(["autoAAC","autoOpus","fresh192","freshAll","fromStart"].contains(mode) && env["APOLO_G0_AAC44_BOUNDARIES_PROFILE"]==scenario,"profile/mode")
        let meta=try XCTUnwrap(G0AAC44BoundariesFixtureData.meta[key])
        rate=meta[0];channels=meta[1]
        let hostFrames=meta[2],skip=meta[3],padding=meta[4],nominal=meta[5]
        let tagged=false // decoded ordinal, not certified audible gapless
        print("G0_4B10777_PROCESS pid=\(getpid()) scenario=\(scenario) fixture=\(key) mode=\(mode) rate=\(rate) channels=\(channels) tagged=\(tagged)")
        XCTAssertFalse(AVPlayerHost.nativeHLSTimedMetadataEnabled)
        let data=try XCTUnwrap(Data(base64Encoded:try XCTUnwrap(G0AAC44BoundariesFixtureData.files[key])))
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+(key.hasPrefix("AAC") ? ".m4a":".opus"))
        try data.write(to:url)
        defer{try? FileManager.default.removeItem(at:url)}
        if env["APOLO_G0_SEEK_PROTECTION_ONLY"] == "1" {
            try require(profile == "Edges" && ((key == "AAC" && mode == "autoAAC") ||
                                               (key == "OPUS" && mode == "autoOpus")),
                        "seek protection fixture or mode")
            try verifySeekProtection(file: url)
            return
        }
        let linear=configured()
        defer{linear.close()}
        try linear.open(url:url,httpHeaders:[:])
        var ref:[Float]=[],timeline:[Int]=[],blocks=0,firstBlock=0,gaps=0
        var frozen:AudioDecoder.G0DecodedMap?
        while let b=try linear.readNextBuffer() {
            let x=try pcm(b),p=try XCTUnwrap(tick(b))
            try require(x.allSatisfy{$0.isFinite},"nonfinite linear PCM")
            if blocks==0 {firstBlock=x.count/channels;frozen=linear.g0DecodedMap}
            if let last=timeline.last,p != last+1 {gaps+=1}
            ref+=x;timeline+=Array(p..<(p+x.count/channels));blocks+=1
        }
        print("G0_4B10777_TAIL hostLastPTS=\(meta[6]) hostLastDuration=\(meta[7]) hostPadding=\(padding) hostFrames=\(hostFrames) engineFrames=\(timeline.count) engineLastPTS=\(timeline.last ?? Int.min) \(linear.g0LastPacketEvidence) \(linear.g0LastFrameEvidence)")
        // Offline candidate from runtime packet/frame evidence only. No trim or host input.
        let packet=Dictionary(uniqueKeysWithValues:linear.g0LastPacketEvidence.split(separator:" ").compactMap { token -> (String,String)? in
            let pair=token.split(separator:"=",maxSplits:1)
            return pair.count==2 ? (String(pair[0]),String(pair[1])):nil
        })
        let frame=Dictionary(uniqueKeysWithValues:linear.g0LastFrameEvidence.split(separator:" ").compactMap { token -> (String,String)? in
            let pair=token.split(separator:"=",maxSplits:1)
            return pair.count==2 ? (String(pair[0]),String(pair[1])):nil
        })
        func tailCandidate(_ pts:Int?,_ duration:Int?,_ framePTS:Int?,_ samples:Int?,_ first:Int?,_ last:Int?,_ contiguous:Bool,_ noSkip:Bool) -> Int? {
            guard let pts,let duration,let framePTS,let samples,let first,let last,
                  contiguous,noSkip,pts==framePTS,duration>0,duration<=samples,
                  pts>=first,pts<=Int32.max,samples<=8192,
                  pts+samples-1==last else {return nil}
            return pts+duration-first
        }
        let p=Int(packet["packetSamplePTS"] ?? ""),dur=Int(packet["packetSampleDuration"] ?? "")
        let fp=Int(frame["frameSamplePTS"] ?? ""),n=Int(frame["frameSamples"] ?? "")
        let contiguous=gaps==0 && timeline.count==((timeline.last ?? -1)-(timeline.first ?? 0)+1)
        let noSkip=packet["packetSkip"]=="none" && packet["packetSideData"]=="0"
        let aac=key.hasPrefix("AAC")
        let effective=aac && frame["frameRate"]==String(rate) && frame["frameChannels"]==String(channels) ? tailCandidate(p,dur,fp,n,timeline.first,timeline.last,contiguous,noSkip):nil
        try require(tailCandidate(100,0,100,1024,0,1123,true,true)==nil &&
                    tailCandidate(100,1025,100,1024,0,1123,true,true)==nil &&
                    tailCandidate(100,544,101,1024,0,1123,true,true)==nil &&
                    tailCandidate(100,544,100,1024,0,1123,false,true)==nil &&
                    tailCandidate(100,544,100,1024,0,1123,true,false)==nil &&
                    tailCandidate(100,544,100,1024,0,1123,true,true)==644,"tail candidate controls")
        print("G0_4B10777_EFFECTIVE eligible=\(effective != nil) candidate=\(effective ?? -1) hostFrames=\(hostFrames) rawFrames=\(timeline.count) hostMatch=\(effective == hostFrames) removed=\(effective.map{timeline.count-$0} ?? -1) negativeControls=true")
        if aac && profile == "Edges" {
            let end = try XCTUnwrap(effective)
            try require(end == hostFrames && end > 0 && timeline.first == 0, "runtime limit preconditions")
            print("G0_4B10778_BEGIN")
            try verifyRuntimeLimit(url: url, end: end, reference: ref, mode: mode)
            print("G0_4B10778_END")
        }
        let projectedEnd=key.hasPrefix("AAC44") ? effective:nil
        if key.hasPrefix("AAC44") {
            let end=try XCTUnwrap(projectedEnd)
            try require(end==hostFrames && end>0 && end+1<timeline.count,"effective-length regression and boundary room")
            let projected=Array(ref.prefix(end*channels))
            try require(projected.count==hostFrames*channels && timeline[end-1]==timeline[0]+end-1,"linear prefix projection")
            let projectedHash=projected.withUnsafeBytes{SHA256.hash(data:Data($0)).map{String(format:"%02x",$0)}.joined()}
            print("G0_4B10777_PROJECTED_LINEAR frames=\(end) raw=\(timeline.count) removed=\(timeline.count-end) lastPTS=\(timeline[end-1]) sha=\(projectedHash)")
        }
        let model=frozen
        try require(model==linear.g0DecodedMap,"immutable first-frame model")
        let modelMismatch=model.map { m in timeline.indices.filter{m.rawPTS(Int64($0)) != Int64(timeline[$0])}.count } ?? 0
        let opus=key.hasPrefix("OPUS")
        let invalidZero=AudioDecoder.G0DecodedMap.derive(opus:opus,initial:0,nominal:Int64(nominal),skip:0,firstPTS:0,firstFrames:Int64(nominal))==nil
        let negativeRejected:Bool
        if let model {
            let invalidShape=AudioDecoder.G0DecodedMap.derive(opus:opus,initial:-model.skip,nominal:model.nominal,skip:model.skip,firstPTS:model.firstPTS,firstFrames:model.firstFrames+1)==nil
            negativeRejected=model.rawPTS(-1)==nil && invalidZero && invalidShape
        } else {negativeRejected=invalidZero}
        print("G0_4B10777_MODEL eligible=\(model != nil) firstPTS=\(model?.firstPTS ?? Int64.min) firstFrames=\(model?.firstFrames ?? 0) gap=\(model?.gap ?? -1) nominal=\(model?.nominal ?? 0) skip=\(model?.skip ?? 0) checked=\(model == nil ? 0:timeline.count) mismatch=\(modelMismatch) negativeRejected=\(negativeRejected)")
        let eligible=linear.g0TimelineEligible
        let normalized=mode=="both" && eligible
        // Host independently establishes decoded length and packet metadata; the
        // sequential engine reference supplies a diagnostic, oracle-assisted
        // index-to-PTS map. No runtime gapless or timestamp mapping is inferred.
        let mapExact=false
        let rawMap = linear.g0RawEligible && timeline.count==hostFrames && firstBlock>0 && zip(timeline,timeline.dropFirst()).allSatisfy{$0.0 < $0.1}
        let certifiedMap=rawMap && linear.g0TimelineUnsupported==0
        try require(!eligible && firstBlock>0,"decoded index reference control")
        if key=="AAC" || key=="OPUS" {try require(certifiedMap && model != nil && modelMismatch==0,"original fixture regression map")}
        try require(timeline.count>=rate*7 && timeline.count<=rate*9,"reference length")
        let hash=ref.withUnsafeBytes{SHA256.hash(data:Data($0)).map{String(format:"%02x",$0)}.joined()}
        let anchor=rate*2+137
        let neg=(0..<(256*channels)).filter{ref[anchor*channels+$0].bitPattern != ref[(anchor+1)*channels+$0].bitPattern}.count
        try require(neg>0,"shifted negative control")
        print("G0_4B10777_LINEAR frames=\(timeline.count) hostFrames=\(hostFrames) buffers=\(blocks) firstPTS=\(timeline.first!) lastPTS=\(timeline.last!) firstBlock=\(firstBlock) gaps=\(gaps) skip=\(skip) padding=\(padding) nominal=\(nominal) runtimeNominal=\(linear.g0NominalSamples) runtimeOffset=\(linear.g0TimelineOffset) eligible=\(eligible) normalized=\(normalized) mapExact=\(mapExact) rawMap=\(rawMap) rawEligible=\(linear.g0RawEligible) certifiedMap=\(certifiedMap) unsupported=\(linear.g0TimelineUnsupported) pcmSHA256=\(hash) shiftMismatch=\(neg)")
        let d=profile=="AfterEOF" ? linear:configured()
        defer{if profile != "AfterEOF" {d.close()}}
        if profile != "AfterEOF" && mode != "fromStart" {
            try d.open(url:url,httpHeaders:[:])
            let b=try XCTUnwrap(d.readNextBuffer()),x=try pcm(b)
            try require(x.elementsEqual(ref.prefix(x.count)) && tick(b)==timeline.first && d.g0TimelineEligible==eligible && d.g0RawEligible==linear.g0RawEligible,"fresh reference")
            try require(d.g0DecodedMap==model,"independent seek decoder initial metadata")
        }
        let autonomous=["autoAAC","autoOpus","fresh192","freshAll"].contains(mode)
        let targets:[Int]
        let boundary=model.map{Int($0.firstFrames+$0.nominal)} ?? firstBlock+nominal
        switch profile {
        case "Edges":targets=[0,firstBlock-1,firstBlock,firstBlock+1,boundary-1,boundary,boundary+1]
        case "RepeatedTail":
            let ordinary=[rate*2,rate*3,rate+1,rate*7+rate*3/4,timeline.count-1]
            if let end=projectedEnd {targets=ordinary+[end-1,end,end+1]} else {targets=ordinary}
        case "AfterEOF":targets=[rate*3]
        default:throw NSError(domain:"G0AAC44Boundaries",code:2)
        }
        for (i,target) in targets.enumerated() {
            if autonomous && d.g0DecodedMap==nil {
                let cursor=d.g0TimelineCursor
                do {
                    try d.g0SeekDecodedOrdinal(Int64(target))
                    try require(false,"unsupported map must reject")
                } catch ApoloError.unsupportedFormat {
                    let unchanged=d.g0TimelineCursor==cursor
                    try require(unchanged,"unsupported seek changed cursor")
                    print("G0_4B10777_OBSERVATION ordinal=\(i+1) target=\(target) status=unsupportedMap exact=false unchanged=\(unchanged)")
                }
                continue
            }
            if mode=="fromStart" {
                let fresh=configured()
                defer{fresh.close()}
                let openStart=DispatchTime.now().uptimeNanoseconds
                try fresh.open(url:url,httpHeaders:[:])
                print("G0_4B10777_FRESH ordinal=\(i+1) openNanos=\(DispatchTime.now().uptimeNanoseconds-openStart)")
                try inspect(fresh,ref,timeline,target,i+1,certifiedMap,true,tagged,false,projectedEnd,true)
            } else {try inspect(d,ref,timeline,target,i+1,certifiedMap && (!autonomous || modelMismatch==0),false,tagged,autonomous,projectedEnd,mode=="freshAll")}
        }
        if profile == "Edges" && (mode == "autoAAC" || mode == "autoOpus") {
            print("G0_LOSSY_RENDERER_BEGIN")
            try verifyRenderer(url: url, limit: effective, timeline: timeline)
            print("G0_LOSSY_RENDERER_END")
        }
        if profile == "Edges" && (mode == "autoAAC" || mode == "autoOpus") {
            print("G0_HTTP_SEEK_BEGIN")
            try verifyHTTPSeek(file: url, data: data)
            print("G0_HTTP_SEEK_END")
        }
        try require(negativeRejected,"negative controls")
        print("G0_4B10777_CONTROL scenario=\(scenario) mode=\(mode) observations=\(targets.count) metadataOff=true")
    }
#endif
    private func scenario(_ key:String,_ profile:String) throws {
#if G0_AAC44_BOUNDARIES_ORACLE
        try run(key,profile)
#else
        throw XCTSkip("runner-only AAC Opus timeline oracle")
#endif
    }
    func testAACEdges() throws {try scenario("AAC","Edges")}
    func testAACRepeatedTail() throws {try scenario("AAC","RepeatedTail")}
    func testAACAfterEOF() throws {try scenario("AAC","AfterEOF")}
    func testOPUSEdges() throws {try scenario("OPUS","Edges")}
    func testOPUSRepeatedTail() throws {try scenario("OPUS","RepeatedTail")}
    func testOPUSAfterEOF() throws {try scenario("OPUS","AfterEOF")}
    func testAAC44MonoEdges() throws {try scenario("AAC44Mono","Edges")}
    func testAAC44MonoRepeatedTail() throws {try scenario("AAC44Mono","RepeatedTail")}
    func testAAC44MonoAfterEOF() throws {try scenario("AAC44Mono","AfterEOF")}
    func testAAC44StereoEdges() throws {try scenario("AAC44Stereo","Edges")}
    func testAAC44StereoRepeatedTail() throws {try scenario("AAC44Stereo","RepeatedTail")}
    func testAAC44StereoAfterEOF() throws {try scenario("AAC44Stereo","AfterEOF")}
    func testAAC44MonoTailAEdges() throws {try scenario("AAC44MonoTailA","Edges")}
    func testAAC44MonoTailARepeatedTail() throws {try scenario("AAC44MonoTailA","RepeatedTail")}
    func testAAC44MonoTailAAfterEOF() throws {try scenario("AAC44MonoTailA","AfterEOF")}
    func testAAC44StereoTailBEdges() throws {try scenario("AAC44StereoTailB","Edges")}
    func testAAC44StereoTailBRepeatedTail() throws {try scenario("AAC44StereoTailB","RepeatedTail")}
    func testAAC44StereoTailBAfterEOF() throws {try scenario("AAC44StereoTailB","AfterEOF")}
    func testAAC48MonoEdges() throws {try scenario("AAC48Mono","Edges")}
    func testAAC48MonoRepeatedTail() throws {try scenario("AAC48Mono","RepeatedTail")}
    func testAAC48MonoAfterEOF() throws {try scenario("AAC48Mono","AfterEOF")}
    func testOPUS20MonoEdges() throws {try scenario("OPUS20Mono","Edges")}
    func testOPUS20MonoRepeatedTail() throws {try scenario("OPUS20Mono","RepeatedTail")}
    func testOPUS20MonoAfterEOF() throws {try scenario("OPUS20Mono","AfterEOF")}
    func testOPUS10StereoEdges() throws {try scenario("OPUS10Stereo","Edges")}
    func testOPUS10StereoRepeatedTail() throws {try scenario("OPUS10Stereo","RepeatedTail")}
    func testOPUS10StereoAfterEOF() throws {try scenario("OPUS10Stereo","AfterEOF")}
    func testOPUS40MonoEdges() throws {try scenario("OPUS40Mono","Edges")}
    func testOPUS40MonoRepeatedTail() throws {try scenario("OPUS40Mono","RepeatedTail")}
    func testOPUS40MonoAfterEOF() throws {try scenario("OPUS40Mono","AfterEOF")}
}
