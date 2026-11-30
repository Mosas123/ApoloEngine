import Foundation
import CoreMedia
import XCTest
@testable import ApoloEngine

final class B105ContentionTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10u.") || event.hasPrefix("g0.b10w.") || event.hasPrefix("g0.b10x.") || event.hasPrefix("g0.b10y.") || event.hasPrefix("g0.b10z.") || event.hasPrefix("g0.b105a.") || event.hasPrefix("g0.b105b.") || event.hasPrefix("g0.b105c.") || event.hasPrefix("renderer.decoderEOF") || event.hasPrefix("renderer.finish") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event + " mono=\(ProcessInfo.processInfo.systemUptime)"); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    @MainActor private final class Heartbeat {
        private let start = ProcessInfo.processInfo.systemUptime
        private var last = ProcessInfo.processInfo.systemUptime
        private(set) var count = 0
        private(set) var maxIntervalMs = 0.0
        var elapsedMs: Double { (ProcessInfo.processInfo.systemUptime - start) * 1000 }
        func tick() {
            let now = ProcessInfo.processInfo.systemUptime
            maxIntervalMs = max(maxIntervalMs, (now-last)*1000)
            last = now
            count += 1
        }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B105_CONTENTION"] == "1")
    }
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "flac", subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }
    @MainActor private func wait(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return condition()
    }
    private func fields(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        for item in line.split(separator: " ") {
            let pair = item.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
        return result
    }
    private func frames(_ events: [String], id: String) -> Int {
        events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == id }
            .reduce(0) { $0 + (fields($1)["frames"].flatMap(Int.init) ?? 0) }
    }
    @MainActor private func snapshot(_ trace: Trace, mode: String, repetition: Int, phase: String, complete: Bool, ready: Bool, state: PlaybackState, remaining: Int) {
        let events = trace.all()
        let start = events.first { $0.hasPrefix("g0.b10x.dispatch ") }.flatMap { fields($0)["mono"].flatMap(Double.init) }
        let phases = ["g0.b105a.reserve", "g0.b105a.cacheBegin", "g0.b105a.cacheEnd", "g0.b105a.workerLaunch", "g0.b105a.workerBegin", "g0.b105a.actualProbeBegin", "g0.b105a.actualProbeEnd", "g0.b105a.workerEnd", "g0.b105a.probeResume", "g0.b10u.ready", "g0.b105a.hostSend", "g0.b105a.hostEnter", "g0.b10y.queued", "g0.b10y.eof", "g0.b10u.attempt", "g0.b10w.prepared", "g0.b10u.advance", "g0.b10u.success", "g0.b105a.finishDispatch", "g0.b105a.stateSubmit", "g0.b105a.stateReceive", "g0.b105a.stateApplied", "g0.b105c.waitBegin", "g0.b105c.waitEnd", "g0.b105c.refillEnter", "g0.b105c.refillExit", "g0.b105c.headGate", "g0.b105c.headRelease", "g0.b10u.bookkeeping", "g0.b10u.drop"]
        var stages: [String:[[String:String]]] = [:]
        for p in phases {
            let matches = events.filter { $0.hasPrefix(p + " ") }.map(fields)
            // Keep bounded refill evidence: count, first and last are sufficient to localize missing progress.
            stages[p] = p.hasPrefix("g0.b105c.refill") && matches.count > 2 ? [matches[0], matches[matches.count-1]] : matches
        }
        var frameCounts: [String:Int] = [:]
        for e in events where e.hasPrefix("g0.b10u.buffer ") {
            let f = fields(e)
            if let id = f["id"], let n = f["frames"].flatMap(Int.init) { frameCounts[id, default: 0] += n }
        }
        let scheduler = events.first { $0.hasPrefix("g0.b105b.scheduler ") }.flatMap { fields($0)["kind"] }
        let row: [String:Any] = ["schema":"apolo.b105.contentionSnapshot.v1","case":mode,"repetition":repetition,"phase":phase,"complete":complete,"ready":ready,"state":String(describing:state),"remaining":remaining,"scheduler":scheduler.map { $0 as Any } ?? NSNull(),"dispatchMono":start.map { $0 as Any } ?? NSNull(),"captureMono":ProcessInfo.processInfo.systemUptime,"stages":stages,"frameCounts":frameCounts,"refillEnterCount":events.filter { $0.hasPrefix("g0.b105c.refillEnter ") }.count,"refillExitCount":events.filter { $0.hasPrefix("g0.b105c.refillExit ") }.count]
        if let data = try? JSONSerialization.data(withJSONObject:row, options:[.sortedKeys]) {
            let a = XCTAttachment(data:data, uniformTypeIdentifier:"public.json")
            a.name = "B105-Contention-\(mode)-\(repetition)-snapshot.json"; a.lifetime = .keepAlways; add(a)
        } else { XCTFail("snapshot serialization") }
    }
    @MainActor private func run(_ mode: String, repetition: Int) async throws {
        #if APOLO_G0_CONTENTION_OVERLAY
        let primaryName = mode == "odd48" || mode == "cross48to44" ? "b10l-odd" : mode == "odd44" || mode == "cross44to48" || mode == "warmCross" ? "b10l-odd44" : "b10l-first"
        let first = try fixture(primaryName)
        let successorName = mode == "odd44" || mode == "cross48to44" ? "b10l-good44" : "b10l-good"
        let source = try fixture(successorName)
        let unique = FileManager.default.temporaryDirectory.appendingPathComponent("b105-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unique) }
        let good = unique.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: good)
        if mode == "warmCross" {
            _ = try await Task.detached(priority: .utility) { try MediaProbe.probe(url: good) }.value
        }
        let tmp = FileManager.default.temporaryDirectory
        let acceptGate = tmp.appendingPathComponent("apolo-b10v-accept-gate")
        let pcmGate = tmp.appendingPathComponent("apolo-b10u-pcm-gate")
        let delayGate = tmp.appendingPathComponent("apolo-b10x-offset-delay")
        let phaseGate = tmp.appendingPathComponent("apolo-b105a-phase")
        let gates = [acceptGate, pcmGate, delayGate, phaseGate]
        for gate in gates { try? FileManager.default.removeItem(at: gate) }
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer {
            for gate in gates { try? FileManager.default.removeItem(at: gate) }
            let attachment = XCTAttachment(string: trace.all().joined(separator: "\n"))
            attachment.name = "B105-Contention-\(mode)-\(repetition)-raw"
            attachment.lifetime = .keepAlways; add(attachment)
            engine.stop()
            engine.setDiagnosticHandler(nil)
        }
        var phase = "load"
        var fullRow = false
        var readyObserved = false
        defer { snapshot(trace, mode: mode, repetition: repetition, phase: phase, complete: fullRow, ready: readyObserved, state: engine.state, remaining: engine.nextTracks.count) }
        let heartbeat = Heartbeat()
        let heartbeatTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                if !Task.isCancelled { heartbeat.tick() }
            }
        }
        defer { heartbeatTask.cancel() }
        engine.limiterEnabled = false
        engine.trackGainDB = 1
        try await engine.load(url: first)
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let initialPCM = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") } }
        XCTAssertTrue(initialPCM)
        let pairedGates = mode == "gatedControl" || mode == "clearAfter"
        let gateAccept = pairedGates || mode == "acceptDelay"
        if gateAccept { try Data().write(to: acceptGate) }
        if pairedGates { try Data().write(to: pcmGate) }
        if mode == "offsetDelay" { try Data().write(to: delayGate) }
        if ["probeDelay", "resumeDelay", "hostDelay"].contains(mode) {
            try Data(mode.utf8).write(to: phaseGate)
        }
        trace.record("g0.b10x.dispatch mode=\(mode)")
        phase = "enqueue"
        await engine.enqueueNext(ApoloTrack(url: good))
        phase = "waitPrepared"
        trace.record("g0.b105c.waitBegin kind=prepared")
        let ready = await wait { trace.all().contains { $0.hasPrefix("g0.b10w.prepared ") } }
        trace.record("g0.b105c.waitEnd kind=prepared ready=\(ready)")
        readyObserved = ready
        XCTAssertTrue(ready)
        phase = "prepared"
        let preparation = try XCTUnwrap(trace.all().first { $0.hasPrefix("g0.b10w.prepared ") })
        let id = try XCTUnwrap(fields(preparation)["id"])
        if gateAccept {
            let entered = await wait { trace.all().contains { $0.hasPrefix("g0.b10u.callback ") } }
            XCTAssertTrue(entered)
            if mode == "acceptDelay" {
                trace.record("g0.b10x.delayAcceptStart")
                try await Task.sleep(for: .milliseconds(2250))
                trace.record("g0.b10x.delayAcceptEnd")
            }
            trace.record("g0.b10x.releaseAccept")
            try FileManager.default.removeItem(at: acceptGate)
        }
        if pairedGates {
            let entered = await wait {
                trace.all().contains { $0.hasPrefix("g0.b10u.opened ") && self.fields($0)["id"] == id && self.fields($0)["phase"] == "pcm" }
            }
            XCTAssertTrue(entered)
            XCTAssertEqual(engine.currentTrack?.url.lastPathComponent, "\(successorName).flac")
            XCTAssertEqual(frames(trace.all(), id: id), 0)
            if mode == "clearAfter" { engine.clearQueue() }
            trace.record("g0.b10x.releasePCM")
            try FileManager.default.removeItem(at: pcmGate)
        }
        phase = "waitFinished"
        let settled = await wait {
            let entries = trace.all()
            let fires = entries.filter { $0.hasPrefix("g0.b10u.fire ") && self.fields($0)["id"] == id }.map(self.fields)
            return fires.contains { fire in
                entries.contains {
                    let f = self.fields($0)
                    return $0.hasPrefix("g0.b105a.stateApplied ") && f["state"] == "finished" &&
                        f["id"] == id && f["token"] == fire["token"] && f["epoch"] == String(epoch)
                }
            } && engine.state == .finished
        }
        XCTAssertTrue(settled)
        phase = "buildFullRow"
        let events = trace.all()
        let firstID = try XCTUnwrap(events.first { $0.hasPrefix("g0.b10u.buffer ") }.flatMap { fields($0)["id"] })
        let primary = events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == firstID }
        let successor = events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == id }
        let firstBuffer = try XCTUnwrap(successor.first)
        let lastPrimary = try XCTUnwrap(primary.last)
        func event(_ prefix: String) throws -> [String: String] {
            fields(try XCTUnwrap(events.first { $0.hasPrefix(prefix) }))
        }
        func number(_ f: [String:String], _ key: String) throws -> Double {
            let n = try XCTUnwrap(f[key].flatMap(Double.init), key)
            XCTAssertTrue(n.isFinite, key)
            return n
        }
        let attempt = try event("g0.b10u.attempt ")
        let dispatch = try event("g0.b10x.dispatch ")
        let queued = try event("g0.b10y.queued ")
        let eof = fields(try XCTUnwrap(events.last { $0.hasPrefix("g0.b10y.eof ") && fields($0)["id"] == firstID && fields($0)["pending"] == "true" }))
        let primaryAdmission = fields(try XCTUnwrap(events.last { $0.hasPrefix("g0.b10y.delivered ") && fields($0)["id"] == firstID }))
        let offset = try event("g0.b10x.offset ")
        let choice = try event("g0.b10z.choice ")
        let primaryRational = fields(try XCTUnwrap(events.last { $0.hasPrefix("g0.b10z.buffer ") && fields($0)["id"] == firstID }))
        let successorRational = events.filter { $0.hasPrefix("g0.b10z.buffer ") && fields($0)["id"] == id }.map(fields)
        let successorFirst = try XCTUnwrap(successorRational.first)
        func rational(_ f: [String:String], _ name: String) throws -> CMTime {
            let value = try XCTUnwrap(f[name + "Value"].flatMap(Int64.init))
            let scale = try XCTUnwrap(f[name + "Scale"].flatMap(Int32.init))
            XCTAssertGreaterThan(scale, 0)
            return CMTime(value: value, timescale: scale)
        }
        let exactEnd = try rational(primaryRational, "end")
        let exactStart = try rational(successorFirst, "pts")
        let chosen = try rational(choice, "chosen")
        let joinExact = CMTimeCompare(exactEnd, exactStart) == 0
        let chosenExact = CMTimeCompare(chosen, exactStart) == 0
        var internalExact = true
        for (a,b) in zip(successorRational, successorRational.dropFirst()) {
            if CMTimeCompare(try rational(a, "end"), try rational(b, "pts")) != 0 { internalExact = false }
        }
        let opened = try event("g0.b10x.opened ")
        let prepared = fields(preparation)
        let callback = try event("g0.b10u.callback ")
        let accepted = try event("g0.b10u.advance ")
        let resolved = try event("g0.b10x.resolve ")
        let committed = try event("g0.b10u.success ")
        let admission = fields(try XCTUnwrap(events.first { $0.hasPrefix("g0.b10x.admission ") && fields($0)["id"] == id }))
        let firstPTS = try number(fields(firstBuffer), "pts")
        let priorEnd = try number(fields(lastPrimary), "end")
        let offsetClock = try number(offset, "clock")
        let offsetEnd = try number(offset, "priorEnd")
        let assignedOffset = try number(offset, "offset")
        let openClock = try number(opened, "clock")
        let resolveClock = try number(resolved, "clock")
        let admitClock = try number(admission, "clock")
        let join = (firstPTS - priorEnd) * 48000
        let predicted = (max(offsetEnd, offsetClock) - priorEnd) * 48000
        let stages = [attempt, offset, opened, prepared, callback, accepted, resolved, committed, admission, fields(firstBuffer)]
        let mono = try stages.map { try number($0, "mono") }
        let ordered = zip(mono, mono.dropFirst()).allSatisfy { $0.0 <= $0.1 }
        let precommitPCM = events.prefix(while: { !$0.hasPrefix("g0.b10u.success ") }).filter {
            $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == id
        }.count
        var internalGap = 0.0
        for (a,b) in zip(successor, successor.dropFirst()) {
            internalGap = max(internalGap, abs(try number(fields(b), "pts") - number(fields(a), "end")) * 48000)
        }
        let delayOffset = events.first { $0.hasPrefix("g0.b10x.delayOffsetEnd ") }.map { fields($0)["elapsedMs"].flatMap(Double.init) ?? -1 } ?? 0
        let acceptDelayStart = events.first { $0.hasPrefix("g0.b10x.delayAcceptStart ") }
        let acceptDelayEnd = events.first { $0.hasPrefix("g0.b10x.delayAcceptEnd ") }
        let actualAcceptDelay = (acceptDelayEnd.flatMap { fields($0)["mono"].flatMap(Double.init) } ?? 0) -
            (acceptDelayStart.flatMap { fields($0)["mono"].flatMap(Double.init) } ?? 0)
        let acceptExpired = events.contains { $0.hasPrefix("g0.b10u.acceptRelease ") && fields($0)["expired"] != "false" }
        let pcmExpired = events.contains { $0.hasPrefix("g0.b10u.releaseOpen ") && fields($0)["gateStillPresent"] != "false" }
        var row: [String:Any] = [:]
        row["schema"] = "apolo.b105.contention.v1"
        row["case"] = mode
        row["repetition"] = repetition
        row["initialPCM"] = initialPCM
        row["settled"] = settled
        row["ordered"] = ordered
        row["precommitPCM"] = precommitPCM
        row["primaryFrames"] = frames(events, id: firstID)
        row["successorFrames"] = frames(events, id: id)
        row["acceptedIDs"] = events.filter { $0.hasPrefix("g0.b10u.advance ") }.compactMap { fields($0)["reservation"] }
        row["rejectedIDs"] = events.filter { $0.hasPrefix("g0.b10u.reject ") }.compactMap { fields($0)["reservation"] }
        row["currentAfter"] = engine.currentTrack?.url.lastPathComponent ?? "none"
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        row["acceptExpired"] = acceptExpired
        row["pcmExpired"] = pcmExpired
        row["acceptGateUsed"] = events.contains { $0.hasPrefix("g0.b10u.acceptRelease ") }
        row["pcmGateUsed"] = events.contains { $0.hasPrefix("g0.b10u.releaseOpen ") }
        row["offsetDelayMs"] = delayOffset
        row["acceptDelayMs"] = actualAcceptDelay * 1000
        row["priorEnd"] = priorEnd
        row["offsetPriorEnd"] = offsetEnd
        row["offsetClock"] = offsetClock
        row["assignedOffset"] = assignedOffset
        row["openClock"] = openClock
        row["resolveClock"] = resolveClock
        row["admissionClock"] = admitClock
        row["firstPTS"] = firstPTS
        row["joinGapFrames"] = join
        row["predictedGapFrames"] = predicted
        row["predictionResidualFrames"] = join - predicted
        row["offsetResidualFrames"] = (assignedOffset - max(offsetEnd, offsetClock)) * 48000
        row["maxInternalGapFrames"] = internalGap
        row["attemptToOffsetMs"] = (mono[1]-mono[0])*1000
        row["openMs"] = (mono[2]-mono[1])*1000
        row["preparedToCallbackMs"] = (mono[4]-mono[3])*1000
        row["callbackToAcceptMs"] = (mono[5]-mono[4])*1000
        row["acceptToResolveMs"] = (mono[6]-mono[5])*1000
        row["commitToAdmissionMs"] = (mono[8]-mono[7])*1000
        row["attemptToFirstPCMms"] = (mono[9]-mono[0])*1000
        let quantized = CMTime(seconds: assignedOffset, preferredTimescale: 600).seconds
        let sampleQuantized = CMTime(seconds: assignedOffset, preferredTimescale: 48000).seconds
        row["quantized600"] = quantized
        row["quantized48000"] = sampleQuantized
        row["quantization600Frames"] = (quantized - assignedOffset) * 48000
        row["quantization48000Frames"] = (sampleQuantized - assignedOffset) * 48000
        row["actualMinusQuantized600Frames"] = (firstPTS - quantized) * 48000
        row["dispatchToHostQueueMs"] = (try number(queued, "mono") - number(dispatch, "mono")) * 1000
        row["hostQueueClock"] = try number(queued, "clock")
        row["hostQueueEnd"] = try number(queued, "priorEnd")
        row["eofReadBeforeClock"] = try number(eof, "before")
        row["eofReadAfterClock"] = try number(eof, "after")
        row["eofReadMs"] = try number(eof, "readMs")
        row["eofEnd"] = try number(eof, "priorEnd")
        row["lastPrimaryAdmissionClock"] = try number(primaryAdmission, "clock")
        row["lastPrimaryToEOFMs"] = (try number(eof, "mono") - number(primaryAdmission, "mono")) * 1000
        row["eofToOffsetMs"] = (try number(offset, "mono") - number(eof, "mono")) * 1000
        row["clockOverrunAtOffsetFrames"] = max(0, offsetClock - offsetEnd) * 48000
        row["clockOverrunAtAdmissionFrames"] = max(0, admitClock - firstPTS) * 48000
        row["clockAdvanceDuringOffsetDelay"] = offsetClock - (try number(eof, "after"))
        row["representation"] = try XCTUnwrap(choice["representation"])
        row["selection"] = try XCTUnwrap(choice["selection"])
        row["priorEndValue"] = exactEnd.value
        row["priorEndScale"] = exactEnd.timescale
        row["firstPTSValue"] = exactStart.value
        row["firstPTSScale"] = exactStart.timescale
        row["chosenValue"] = chosen.value
        row["chosenScale"] = chosen.timescale
        row["joinExact"] = joinExact
        row["chosenExact"] = chosenExact
        row["internalExact"] = internalExact
        row["primaryRate"] = try XCTUnwrap(primaryRational["rate"].flatMap(Int.init))
        row["successorRate"] = try XCTUnwrap(successorFirst["rate"].flatMap(Int.init))
        row["roundedPTSCount"] = successorRational.filter { $0["rounded"] == "true" }.count
        let reservation = try event("g0.b105a.reserve ")
        let cacheBegin = try event("g0.b105a.cacheBegin ")
        let cacheEnd = try event("g0.b105a.cacheEnd ")
        let resume = try event("g0.b105a.probeResume ")
        let send = try event("g0.b105a.hostSend ")
        let hostEnter = try event("g0.b105a.hostEnter ")
        func stageMs(_ a: [String:String], _ b: [String:String]) throws -> Double {
            (try number(b, "mono") - number(a, "mono")) * 1000
        }
        func jsonNumber(_ value: Double?) -> Any {
            if let value { return value }
            return NSNull()
        }
        let workerBegin = events.first { $0.hasPrefix("g0.b105a.workerBegin ") }.map(fields)
        let workerEnd = events.first { $0.hasPrefix("g0.b105a.workerEnd ") }.map(fields)
        let actualProbeBegin = events.first { $0.hasPrefix("g0.b105a.actualProbeBegin ") }.map(fields)
        let actualProbeEnd = events.first { $0.hasPrefix("g0.b105a.actualProbeEnd ") }.map(fields)
        let launch = events.first { $0.hasPrefix("g0.b105a.workerLaunch ") }.map(fields)
        row["cacheHit"] = cacheEnd["hit"] == "true"
        row["reserveToCacheMs"] = try stageMs(reservation, cacheBegin)
        row["cacheLookupMs"] = try stageMs(cacheBegin, cacheEnd)
        row["workerLaunchToEntryMs"] = jsonNumber(try launch.flatMap { a in try workerBegin.map { b in try stageMs(a,b) } })
        row["workerMs"] = jsonNumber(try workerBegin.flatMap { a in try workerEnd.map { b in try stageMs(a,b) } })
        row["actualProbeMs"] = jsonNumber(try actualProbeBegin.flatMap { a in try actualProbeEnd.map { b in try stageMs(a,b) } })
        row["workerEndToResumeMs"] = jsonNumber(try workerEnd.map { try stageMs($0,resume) })
        row["resumeToSendMs"] = try stageMs(resume, send)
        row["sendToHostEntryMs"] = try stageMs(send, hostEnter)
        row["hostEntryToQueueMs"] = try stageMs(hostEnter, queued)
        let successorEOF = events.filter { $0.hasPrefix("g0.b10y.eof ") && fields($0)["id"] == id }.map(fields)
        let schedules = events.filter { $0.hasPrefix("g0.b10u.schedule ") && fields($0)["id"] == id }.map(fields)
        let fires = events.filter { $0.hasPrefix("g0.b10u.fire ") && fields($0)["id"] == id }.map(fields)
        let cancels = events.filter { $0.hasPrefix("g0.b10u.cancel ") && fields($0)["id"] == id }.map(fields)
        let publishes = events.filter { $0.hasPrefix("g0.b105a.publish ") && fields($0)["id"] == id && fields($0)["state"] == "finished" }.map(fields)
        let finishDispatches = events.filter { $0.hasPrefix("g0.b105a.finishDispatch ") && fields($0)["id"] == id }.map(fields)
        let finishToken = fires.last?["token"]
        func matchingFinish(_ prefix: String) -> [[String:String]] {
            events.filter {
                let f = fields($0)
                return $0.hasPrefix(prefix) && f["state"] == "finished" && f["id"] == id &&
                    f["epoch"] == String(epoch) && finishToken != nil && f["token"] == finishToken
            }.map(fields)
        }
        let submits = matchingFinish("g0.b105a.stateSubmit ")
        let received = matchingFinish("g0.b105a.stateReceive ")
        let applied = matchingFinish("g0.b105a.stateApplied ")
        row["finishToken"] = finishToken.map { $0 as Any } ?? NSNull()
        row["otherFinishApplyCount"] = events.filter { $0.hasPrefix("g0.b105a.stateApplied ") && fields($0)["state"] == "finished" && fields($0)["id"] != id }.count
        row["successorEOFCount"] = successorEOF.count
        row["scheduleCount"] = schedules.count
        row["fireCount"] = fires.count
        row["cancelCount"] = cancels.count
        row["finishPublishCount"] = publishes.count
        row["finishDispatchCount"] = finishDispatches.count
        row["finishSubmitCount"] = submits.count
        row["finishDispatchToSubmitMs"] = jsonNumber(try finishDispatches.last.flatMap { a in try submits.last.map { b in try stageMs(a,b) } })
        row["finishSubmitToReceiveMs"] = jsonNumber(try submits.last.flatMap { a in try received.last.map { b in try stageMs(a,b) } })
        row["finishReceiveCount"] = received.count
        row["finishApplyCount"] = applied.count
        row["finishScheduleToFireMs"] = jsonNumber(try schedules.last.flatMap { a in try fires.last.map { b in try stageMs(a,b) } })
        row["finishExpectedDelayMs"] = jsonNumber(schedules.last.flatMap { $0["remaining"].flatMap(Double.init) }.map { ($0 + 0.3)*1000 })
        row["finishPublishToReceiveMs"] = jsonNumber(try publishes.last.flatMap { a in try received.last.map { b in try stageMs(a,b) } })
        row["finishReceiveToApplyMs"] = jsonNumber(try received.last.flatMap { a in try applied.last.map { b in try stageMs(a,b) } })
        row["phaseDelayMs"] = events.first { $0.hasPrefix("g0.b105a.delayEnd ") }.flatMap { fields($0)["ms"].flatMap(Double.init) } ?? 0
        row["phaseDelayKind"] = events.first { $0.hasPrefix("g0.b105a.delayEnd ") }.flatMap { fields($0)["kind"] } ?? "none"
        row["tokenBumps"] = events.filter { $0.hasPrefix("g0.b105a.token ") }.count
        let scheduler = try event("g0.b105b.scheduler ")
        row["scheduler"] = try XCTUnwrap(scheduler["kind"])
        row["workerBeginCount"] = events.filter { $0.hasPrefix("g0.b105a.workerBegin ") }.count
        row["workerEndCount"] = events.filter { $0.hasPrefix("g0.b105a.workerEnd ") }.count
        row["actualProbeCount"] = events.filter { $0.hasPrefix("g0.b105a.actualProbeBegin ") }.count
        row["probeSucceeded"] = events.contains { $0.hasPrefix("g0.b105b.probeResult ") && fields($0)["ok"] == "true" }
        row["probeResultCount"] = events.filter { $0.hasPrefix("g0.b105b.probeResult ") }.count
        row["heartbeatSamples"] = heartbeat.count
        row["heartbeatMaxIntervalMs"] = heartbeat.maxIntervalMs
        row["heartbeatElapsedMs"] = heartbeat.elapsedMs
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B105-Contention-\(mode)-\(repetition).json"; attachment.lifetime = .keepAlways; add(attachment)
        fullRow = true
        phase = "complete"
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B105-Contention-\(mode)-\(repetition)-trace"; log.lifetime = .keepAlways; add(log)
        #endif
    }
    @MainActor func testUngated1() async throws { try await run("ungated", repetition: 1) }
    @MainActor func testUngated2() async throws { try await run("ungated", repetition: 2) }
    @MainActor func testOdd481() async throws { try await run("odd48", repetition: 1) }
    @MainActor func testOdd482() async throws { try await run("odd48", repetition: 2) }
    @MainActor func testOdd441() async throws { try await run("odd44", repetition: 1) }
    @MainActor func testOdd442() async throws { try await run("odd44", repetition: 2) }
    @MainActor func testCross48to441() async throws { try await run("cross48to44", repetition: 1) }
    @MainActor func testCross48to442() async throws { try await run("cross48to44", repetition: 2) }
    @MainActor func testCross44to481() async throws { try await run("cross44to48", repetition: 1) }
    @MainActor func testCross44to482() async throws { try await run("cross44to48", repetition: 2) }
    @MainActor func testCross44to483() async throws { try await run("cross44to48", repetition: 3) }
    @MainActor func testCross44to484() async throws { try await run("cross44to48", repetition: 4) }
    @MainActor func testWarmCross1() async throws { try await run("warmCross", repetition: 1) }
    @MainActor func testWarmCross2() async throws { try await run("warmCross", repetition: 2) }
    @MainActor func testOffsetDelay1() async throws { try await run("offsetDelay", repetition: 1) }
    @MainActor func testAcceptDelay1() async throws { try await run("acceptDelay", repetition: 1) }
    @MainActor func testClearAfter1() async throws { try await run("clearAfter", repetition: 1) }
    @MainActor func testResumeDelay1() async throws { try await run("resumeDelay", repetition: 1) }
    @MainActor func testHostDelay1() async throws { try await run("hostDelay", repetition: 1) }

    @MainActor private func invalidatePreparation(_ mode: String) async throws {
        #if APOLO_G0_CONTENTION_OVERLAY
        let first = try fixture("b10l-long")
        let source = try fixture("b10l-good")
        let unique = FileManager.default.temporaryDirectory.appendingPathComponent("b105-cancel-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unique) }
        let good = unique.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: good)
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("apolo-b105b-prepare-gate")
        try? FileManager.default.removeItem(at: gate)
        try Data().write(to: gate)
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer {
            try? FileManager.default.removeItem(at: gate)
            let log = XCTAttachment(string: trace.all().joined(separator: "\n"))
            log.name = "B105-Contention-invalidate-\(mode)-trace"
            log.lifetime = .keepAlways; add(log)
            engine.stop()
            engine.setDiagnosticHandler(nil)
        }
        try await engine.load(url: first)
        let epoch = engine.loadEpoch
        let initial = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") } }
        XCTAssertTrue(initial)
        let task = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url: good)) }
        let reached = await wait { trace.all().contains { $0.hasPrefix("g0.b105b.prepareGate ") } }
        XCTAssertTrue(reached)
        if mode == "clear" { engine.clearQueue() } else { engine.stop() }
        trace.record("g0.b105b.invalidate kind=\(mode)")
        try FileManager.default.removeItem(at: gate)
        await task.value
        let dropped = await wait { trace.all().contains { $0.hasPrefix("g0.b10u.drop ") && self.fields($0)["reservation"] == "1" } }
        let events = trace.all()
        let expired = events.contains { $0.hasPrefix("g0.b105b.prepareRelease ") && self.fields($0)["expired"] == "true" }
        let sent = events.filter { $0.hasPrefix("g0.b105a.hostSend ") && fields($0)["reservation"] == "1" }.count
        let accepted = events.filter { $0.hasPrefix("g0.b10u.advance ") && fields($0)["reservation"] == "1" }.count
        let scheduler = try XCTUnwrap(events.first { $0.hasPrefix("g0.b105b.scheduler ") }.flatMap { fields($0)["kind"] })
        let finishedWorker = events.filter { $0.hasPrefix("g0.b105a.workerEnd ") }.count
        let row: [String:Any] = ["schema":"apolo.b105.schedulerInvalidation.v1","case":mode,"scheduler":scheduler,"initial":initial,"reached":reached,"dropped":dropped,"expired":expired,"hostSent":sent,"accepted":accepted,"workerEndCount":finishedWorker,"remaining":engine.nextTracks.count,"epochChanged":engine.loadEpoch != epoch]
        let a = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options:[.sortedKeys]), uniformTypeIdentifier:"public.json")
        a.name = "B105-Contention-invalidate-\(mode).json"; a.lifetime = .keepAlways; add(a)
        XCTAssertTrue(dropped)
        XCTAssertFalse(expired)
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(engine.nextTracks.count, 0)
        #endif
    }
    @MainActor func testInvalidatePreparationClear() async throws { try await invalidatePreparation("clear") }
    @MainActor func testInvalidatePreparationStop() async throws { try await invalidatePreparation("stop") }
    @MainActor private func multi(_ mode: String) async throws {
        #if APOLO_G0_CONTENTION_OVERLAY
        let first = try fixture("b10l-long")
        let unique = FileManager.default.temporaryDirectory.appendingPathComponent("b105c-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unique) }
        let urls = try ["b10l-good","b10l-other","b10l-late"].map { name -> URL in
            // b10l-late.flac is the inherited intentional configure-failure sentinel.
            // Keep its bytes, but use a neutral basename for this successful FIFO control.
            let url = unique.appendingPathComponent((name == "b10l-late" ? "b10l-third" : name)+".flac")
            try FileManager.default.copyItem(at: fixture(name), to:url)
            return url
        }
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("apolo-b105c-head-gate")
        try? FileManager.default.removeItem(at: gate)
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls:false, managesAudioSession:false)
        engine.setDiagnosticHandler { trace.record($0) }
        var phase = "load", complete = false, ready = false
        defer {
            snapshot(trace, mode:mode, repetition:1, phase:phase, complete:complete, ready:ready, state:engine.state, remaining:engine.nextTracks.count)
            try? FileManager.default.removeItem(at:gate)
            let a = XCTAttachment(string:trace.all().joined(separator:"\n"))
            a.name = "B105-Contention-\(mode)-raw"; a.lifetime = .keepAlways; add(a)
            engine.stop(); engine.setDiagnosticHandler(nil)
        }
        try await engine.load(url:first)
        let epoch = engine.loadEpoch
        let initial = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") } }
        XCTAssertTrue(initial)
        try Data().write(to:gate)
        trace.record("g0.b10x.dispatch mode=\(mode)")
        phase = "headGate"
        let one = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url:urls[0])) }
        let head = await wait { trace.all().contains { $0.hasPrefix("g0.b105c.headGate ") } }
        XCTAssertTrue(head)
        let two = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url:urls[1])) }
        let secondReserved = await wait { trace.all().contains { $0.hasPrefix("g0.b105a.reserve ") && self.fields($0)["reservation"] == "2" } }
        XCTAssertTrue(secondReserved)
        let three = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url:urls[2])) }
        phase = "waitBehindHead"
        let behind = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10u.bookkeeping reason=dispatch ") && self.fields($0)["prepared"] == "2" && self.fields($0)["sent"] == "0" }
        }
        let before = trace.all()
        let sentBefore = before.filter { $0.hasPrefix("g0.b105a.hostSend ") }.count
        ready = behind
        XCTAssertTrue(behind)
        XCTAssertEqual(sentBefore,0)
        if mode == "multiClear" { engine.clearQueue() }
        if mode == "multiStop" { engine.stop() }
        trace.record("g0.b105c.invalidate kind=\(mode)")
        try? FileManager.default.removeItem(at:gate)
        await one.value; await two.value; await three.value
        phase = "settle"
        let fifo = mode == "multiFIFO"
        let settled = await wait {
            if !fifo { return trace.all().contains { $0.hasPrefix("g0.b10u.drop ") && self.fields($0)["reservation"] == "1" } && engine.nextTracks.isEmpty }
            let es = trace.all()
            guard let p = es.last(where: { $0.hasPrefix("g0.b10w.prepared ") && self.fields($0)["reservation"] == "3" }), let id = self.fields(p)["id"] else { return false }
            let fire = es.last { $0.hasPrefix("g0.b10u.fire ") && self.fields($0)["id"] == id }
            guard let token = fire.flatMap({ self.fields($0)["token"] }) else { return false }
            return es.contains { $0.hasPrefix("g0.b105a.stateApplied ") && self.fields($0)["state"] == "finished" && self.fields($0)["id"] == id && self.fields($0)["token"] == token && self.fields($0)["epoch"] == String(epoch) } && engine.state == .finished && engine.nextTracks.isEmpty
        }
        let es = trace.all()
        func ids(_ prefix:String) -> [String] { es.filter { $0.hasPrefix(prefix) }.compactMap { fields($0)["reservation"] } }
        let sends = ids("g0.b105a.hostSend "), accepts = ids("g0.b10u.advance "), commits = ids("g0.b10u.success ")
        let opens = es.filter { $0.hasPrefix("g0.b10w.prepared ") }.map(fields)
        let successorFrames = opens.map { f in f["id"].map { frames(es,id:$0) } ?? 0 }
        let primaryID = es.first { $0.hasPrefix("g0.b10u.buffer ") }.flatMap { fields($0)["id"] }
        let knownIDs = Set(opens.compactMap { $0["id"] } + (primaryID.map { [$0] } ?? []))
        let unexpectedFrames = es.filter { $0.hasPrefix("g0.b10u.buffer ") && !knownIDs.contains(fields($0)["id"] ?? "") }.reduce(0) { $0 + (fields($1)["frames"].flatMap(Int.init) ?? 0) }
        let primaryFrames = primaryID.map { frames(es,id:$0) } ?? 0
        let noEarly = opens.allSatisfy { f in
            guard let id = f["id"], let firstBuffer = es.firstIndex(where:{ $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == id }), let commit = es.firstIndex(where:{ $0.hasPrefix("g0.b10u.success ") && fields($0)["id"] == id }) else { return false }
            return commit < firstBuffer
        }
        let bookkeeping = es.last { $0.hasPrefix("g0.b10u.bookkeeping ") }.map(fields) ?? [:]
        let expired = es.contains { $0.hasPrefix("g0.b105c.headRelease ") && fields($0)["expired"] == "true" }
        let scheduler = try XCTUnwrap(es.first { $0.hasPrefix("g0.b105b.scheduler ") }.flatMap { fields($0)["kind"] })
        let row:[String:Any] = ["schema":"apolo.b105.contentionMulti.v1","case":mode,"scheduler":scheduler,"initial":initial,"head":head,"secondReserved":secondReserved,"behind":behind,"sentBefore":sentBefore,"settled":settled,"expired":expired,"sends":sends,"accepts":accepts,"commits":commits,"successorFrames":successorFrames,"primaryFrames":primaryFrames,"unexpectedFrames":unexpectedFrames,"noEarly":noEarly,"workerEnds":ids("g0.b105a.workerEnd ").sorted(),"drops":ids("g0.b10u.drop "),"preparedRemaining":bookkeeping["prepared"] ?? "unknown","sentRemaining":bookkeeping["sent"] ?? "unknown","remaining":engine.nextTracks.count,"epochChanged":engine.loadEpoch != epoch,"state":String(describing:engine.state)]
        let a = XCTAttachment(data:try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys]),uniformTypeIdentifier:"public.json")
        a.name="B105-Contention-\(mode).json"; a.lifetime = .keepAlways; add(a)
        complete = true; phase = "complete"
        XCTAssertTrue(settled)
        XCTAssertFalse(expired)
        XCTAssertEqual(sends, fifo ? ["1","2","3"] : [])
        XCTAssertEqual(accepts, fifo ? ["1","2","3"] : [])
        XCTAssertEqual(commits, fifo ? ["1","2","3"] : [])
        XCTAssertEqual(successorFrames, fifo ? [48000,48000,48000] : [])
        XCTAssertTrue(noEarly)
        XCTAssertEqual(unexpectedFrames,0)
        if fifo { XCTAssertEqual(primaryFrames,384000) }
        XCTAssertEqual(engine.nextTracks.count,0)
        #endif
    }
    @MainActor func testMultiFIFO() async throws { try await multi("multiFIFO") }
    @MainActor func testMultiClear() async throws { try await multi("multiClear") }
    @MainActor func testMultiStop() async throws { try await multi("multiStop") }
}
