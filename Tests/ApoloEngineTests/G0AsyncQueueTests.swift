import AVFoundation
import AudioToolbox
import Foundation
import XCTest
@testable import ApoloEngine

final class G0AsyncQueueTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_ASYNC_QUEUE"] == "1")
    }
    fileprivate static func fixture(seconds: Double, marker: Int16) throws -> URL {
        let rate=48000,n=Int(Double(rate)*seconds)
        var data=Data()
        func ascii(_ s:String){data.append(contentsOf:s.utf8)}
        func integer<T:FixedWidthInteger>(_ x:T){var v=x.littleEndian;withUnsafeBytes(of:&v){data.append(contentsOf:$0)}}
        ascii("RIFF");integer(UInt32(36+n*4));ascii("WAVEfmt ");integer(UInt32(16));integer(UInt16(1));integer(UInt16(2))
        integer(UInt32(rate));integer(UInt32(rate*4));integer(UInt16(4));integer(UInt16(16));ascii("data");integer(UInt32(n*4))
        for i in 0..<n {integer(Int16(i%127)*16-marker);integer(Int16(i%97)*16-marker)}
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".wav")
        try data.write(to:url);return url
    }
#if G0_ASYNC_QUEUE
    private func nativeFixture() throws -> URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".m4a")
        let format=AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
        let settings:[String:Any]=[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:2,AVEncoderBitRateKey:128000]
        let file=try AVAudioFile(forWriting:url,settings:settings,commonFormat:.pcmFormatFloat32,interleaved:false)
        let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48000)!
        buffer.frameLength=48000
        for ch in 0..<2 {for i in 0..<48000{buffer.floatChannelData![ch][i]=Float(i%97-48)/512}}
        for _ in 0..<8 {try file.write(from:buffer)}
        return url
    }
    @MainActor private func wait(_ condition:()->Bool,seconds:Double=12) async -> Bool{
        let deadline=ProcessInfo.processInfo.systemUptime+seconds
        while !condition() && ProcessInfo.processInfo.systemUptime<deadline{try? await Task.sleep(for:.milliseconds(10))}
        return condition()
    }
    private final class Events: @unchecked Sendable {
        private let lock=NSLock()
        private var lines=[String]()
        func record(_ line:String){lock.lock();lines.append(line);lock.unlock()}
        func all()->[String]{lock.lock();defer{lock.unlock()};return lines}
    }
    @MainActor private func require(_ condition:Bool,_ message:String) throws{
        guard condition else {
            XCTFail(message)
            throw NSError(domain:"G0Prerequisite",code:1,userInfo:[NSLocalizedDescriptionKey:message])
        }
    }
    @MainActor private func load(_ e:ApoloEngine,_ url:URL,_ route:AudioRoute,_ events:Events) async throws{
        try await e.load(url:url)
        let epoch=e.loadEpoch
        try require(e.diagnostics.route==route,"actual route mismatch")
        try require(e.currentTrack?.url==url,"actual track mismatch")
        if route == .libavcodec {
            let marker="g0.rendererEnqueued epoch=\(epoch) "
            let enqueued=await wait{events.all().contains{$0.hasPrefix(marker)}}
            try require(enqueued,"no first renderer enqueue for active epoch")
            let first=e.currentTime
            let advanced=await wait({e.currentTime >= first+0.15},seconds:4)
            try require(advanced,"renderer clock did not advance 150ms")
            let second=e.currentTime
            let state=e.state
            print("G0_4B105_START route=libavcodec epoch=\(epoch) firstPCM=true clockAdvanced=true state=\(state) clockBefore=\(first) clockAfter=\(second)")
            // Observe public state, do not manufacture Playing via play().
            // A missing finite Playing transition is a finding, not a startup prerequisite.
        }else{
            let playing=await wait{e.state == .playing}
            try require(playing,"native route must publish playing")
            let first=e.currentTime
            let advanced=await wait({e.currentTime >= first+0.15},seconds:4)
            try require(advanced,"native clock did not advance 150ms")
            print("G0_4B105_START route=avPlayer epoch=\(epoch) clockAdvanced=true state=\(e.state) clockBefore=\(first) clockAfter=\(e.currentTime)")
        }
        e.pause()
        let paused=await wait{e.state == .paused}
        try require(paused,"actual route must pause")
        let before=e.currentTime
        try await Task.sleep(for:.milliseconds(150))
        let drift=abs(e.currentTime-before)
        try require(drift<0.05,"paused clock drift exceeded 50ms")
        print("G0_4B105_PAUSE route=\(route) epoch=\(epoch) drift=\(drift)")
    }
    @MainActor private func run(_ name:String) async throws{
        print("G0_4B105_PROCESS pid=\(getpid()) scenario=\(name)")
        XCTAssertFalse(AVPlayerHost.nativeHLSTimedMetadataEnabled)
        let a=try nativeFixture(),b=try nativeFixture(),c=try nativeFixture(),w=try Self.fixture(seconds:8,marker:500),z=try Self.fixture(seconds:8,marker:250)
        defer{for u in [a,b,c,w,z]{try? FileManager.default.removeItem(at:u)}}
        let e=ApoloEngine(managesSystemMediaControls:false,managesAudioSession:false)
        let events=Events();e.setDiagnosticHandler{events.record($0)}
        e.limiterEnabled=false
        defer{e.g0ReleaseQueueGate();e.stop()}
        let initialLibav=name=="ClearLibav" || name=="SwitchToNative"
        try await load(e,initialLibav ? w:a,initialLibav ? .libavcodec:.avPlayer,events)
        let target=initialLibav ? z:b
        let old=e.loadEpoch
        e.g0ArmQueueGate()
        let task=Task{@MainActor in await e.enqueueNext(ApoloTrack(url:target))}
        let held=await wait{e.g0QueueGateEntered}
        try require(held,"enqueue must reach post-probe gate")
        try require(e.g0QueueProbeSucceeded,"local probe must succeed before suspension")
        try require(e.nextTracks.count==1 && e.nextTracks.first?.url==target,"engine upcoming reservation missing")
        let beforeNative=e.g0NativeURLs().contains(target)
        let beforeLibav=await e.g0DecoderNext()
        try require(!beforeNative && beforeLibav != target,"target already dispatched")
        if name=="ClearNative" || name=="ClearLibav"{
            e.clearQueue()
            try require(e.nextTracks.isEmpty,"clear must empty engine queue")
        }else if name=="StopNative"{
            e.stop()
            try require(e.currentTrack==nil && e.nextTracks.isEmpty,"stop must empty engine queue")
        }else if name=="ReloadNative"{
            try await load(e,c,.avPlayer,events)
        }else if name=="SwitchToLibav"{
            try await load(e,w,.libavcodec,events)
        }else if name=="SwitchToNative"{
            try await load(e,c,.avPlayer,events)
        }
        let epoch=e.loadEpoch
        e.g0ReleaseQueueGate()
        await task.value
        let native=e.g0NativeURLs().contains(target)
        let decoder=await e.g0DecoderNext()==target
        let engine=e.nextTracks.contains{$0.url==target}
        // Original implementation: no ownership check after suspended probe.
        // Observe actual host insertion/assignment, not just engine bookkeeping.
        if name=="ClearLibav" || name=="SwitchToLibav" {
            try require(decoder && !native,"expected original decoder assignment")
        }else{
            try require(native && !decoder,"expected original native insertion")
        }
        let cleared=name=="ClearNative" || name=="ClearLibav" || name=="StopNative"
        try require(engine == !cleared,"unexpected queue reservation after command")
        try require((old==epoch)==(name=="ClearNative" || name=="ClearLibav" || name=="Normal"),"unexpected epoch")
        print("G0_4B105_CONTROL scenario=\(name) engineContains=\(engine) nativeContains=\(native) decoderContains=\(decoder) probe=true dispatched=true metadataOff=true")
        print("G0_4B105_OBSERVATION scenario=\(name) oldEpoch=\(old) epoch=\(epoch) state=\(e.state) current=\(e.currentTrack != nil) nativeCount=\(e.g0NativeURLs().count)")
        e.stop()
        let finalDecoder=await e.g0DecoderNext()
        try require(e.currentTrack==nil && e.nextTracks.isEmpty && e.g0NativeURLs().isEmpty && finalDecoder==nil,"final stop cleanup")
        print("G0_4B105_STOP scenario=\(name) empty=true")
    }
#endif
    @MainActor private func scenario(_ name:String) async throws{
#if G0_ASYNC_QUEUE
        try await run(name)
#else
        throw XCTSkip("runner-only async queue observation")
#endif
    }
    @MainActor func testClearNative() async throws{try await scenario("ClearNative")}
    @MainActor func testClearLibav() async throws{try await scenario("ClearLibav")}
    @MainActor func testStopNative() async throws{try await scenario("StopNative")}
    @MainActor func testReloadNative() async throws{try await scenario("ReloadNative")}
    @MainActor func testSwitchToLibav() async throws{try await scenario("SwitchToLibav")}
    @MainActor func testSwitchToNative() async throws{try await scenario("SwitchToNative")}
    @MainActor func testNormal() async throws{try await scenario("Normal")}
}

/// Exercises the public engine queue and real libav renderer in ordinary CI.
final class QueueHostOrderTests: XCTestCase {
    @MainActor
    func testConcurrentEnqueuesWithDuplicateTrack() async throws {
        let current = try G0AsyncQueueTests.fixture(seconds: 4, marker: 500)
        defer { try? FileManager.default.removeItem(at: current) }
        let first = try G0AsyncQueueTests.fixture(seconds: 2, marker: 250)
        defer { try? FileManager.default.removeItem(at: first) }
        let second = try G0AsyncQueueTests.fixture(seconds: 2, marker: 750)
        defer { try? FileManager.default.removeItem(at: second) }

        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        defer { engine.stop() }
        try await engine.load(url: current)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        engine.pause()
        for _ in 0..<100 {
            if engine.state == .paused { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard engine.state == .paused else {
            XCTFail("Renderer did not acknowledge pause")
            return
        }

        let duplicate = ApoloTrack(url: first)
        let distinct = ApoloTrack(url: second)
        async let a: Void = engine.enqueueNext(duplicate)
        async let b: Void = engine.enqueueNext(distinct)
        async let c: Void = engine.enqueueNext(duplicate)
        _ = await (a, b, c)
        let reserved = engine.nextTracks.map(\.url)
        XCTAssertEqual(reserved.filter { $0 == first }.count, 2)
        XCTAssertEqual(reserved.filter { $0 == second }.count, 1)
        XCTAssertEqual(reserved.count, 3)

        engine.play()
        for _ in 0..<500 {
            if engine.currentTrack?.url != current || engine.state == .finished { break }
            if case .failed = engine.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let observed = engine.currentTrack?.url
        let advanced = observed != nil && observed != current
        let fifo = advanced && observed == reserved.first
        let remaining = engine.nextTracks.map(\.url)
        let remainderMatches = advanced && remaining == Array(reserved.dropFirst())
        // The live callback and order are the audit outputs. A mismatch is
        // evidence to investigate while the reference reservation checks stay strict.
        print("G0_QUEUE_HOST_RESULT advanced=\(advanced) fifo=\(fifo) remainderMatches=\(remainderMatches) reserved=\(reserved.count) remaining=\(remaining.count) state=\(engine.state)")
    }
}

final class HostProbeCancellationTests: XCTestCase {
    @MainActor
    func testStopDuringPendingRemoteProbe() async throws {
        try await observePendingProbe(replace: false)
    }

    @MainActor
    func testReplaceDuringPendingRemoteProbe() async throws {
        try await observePendingProbe(replace: true)
    }

    @MainActor
    private func observePendingProbe(replace: Bool) async throws {
        let local = try G0AsyncQueueTests.fixture(seconds: 4, marker: 250)
        defer { try? FileManager.default.removeItem(at: local) }
        let endpoint = G0R15EndpointState()
        endpoint.configure(payload: try Data(contentsOf: local), range: false)
        // Hold the first response long enough to invalidate the load while
        // the finite-source probe is still waiting for its bytes.
        let server = try G0R15LoopbackServer(endpoint: endpoint, delayMS: 1000)
        defer { server.stop() }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        defer { engine.stop() }
        let old = Task { @MainActor in
            do {
                try await engine.load(url: server.url)
                return (true, ProcessInfo.processInfo.systemUptime)
            } catch {
                return (false, ProcessInfo.processInfo.systemUptime)
            }
        }
        defer { old.cancel() }

        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while endpoint.snapshot().isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !endpoint.snapshot().isEmpty else {
            server.stop()
            _ = await old.value
            XCTFail("Remote probe never requested the fixture")
            return
        }

        let epoch = engine.loadEpoch
        let commandTime = ProcessInfo.processInfo.systemUptime
        old.cancel()
        if replace {
            try await engine.load(url: local)
        } else {
            engine.stop()
        }
        let (returnedNormally, finishedAt) = await old.value
        XCTAssertNotEqual(engine.loadEpoch, epoch)
        XCTAssertEqual(engine.currentTrack?.url, replace ? local : nil)
        if !replace {
            XCTAssertEqual(engine.state, .idle)
            XCTAssertTrue(engine.nextTracks.isEmpty)
        }
        // Measure late completion separately from stale state publication.
        // A worker may finish even though its result was discarded by epoch.
        let settleMS = (finishedAt - commandTime) * 1000
        print("G0_HOST_PROBE_RESULT replace=\(replace) normalReturn=\(returnedNormally) settleMS=\(settleMS) requests=\(endpoint.snapshot().count)")
    }
}

final class HostInterruptionTests: XCTestCase {
    @MainActor
    func testSystemResumeRestoresInterruptedPlayback() async throws {
        try await observeInterruption(userPauses: false)
    }

    @MainActor
    func testUserPauseOverridesSystemResume() async throws {
        try await observeInterruption(userPauses: true)
    }

    @MainActor
    private func observeInterruption(userPauses: Bool) async throws {
        let file = try G0AsyncQueueTests.fixture(seconds: 8, marker: 375)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = ApoloEngine(managesSystemMediaControls: false)
        defer { engine.stop() }
        try await engine.load(url: file)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        engine.play()
        guard try await waitUntil({ engine.state == .playing && engine.currentTime > 0.1 }) else {
            XCTFail("Playback did not start before interruption")
            return
        }

        let epoch = engine.loadEpoch
        post(.began)
        guard try await waitUntil({ engine.state == .paused }) else {
            XCTFail("Interruption did not pause playback")
            return
        }
        let pausedAt = engine.currentTime
        if userPauses { engine.pause() }
        post(.ended, options: .shouldResume)

        if userPauses {
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(engine.state, .paused)
            XCTAssertLessThan(abs(engine.currentTime - pausedAt), 0.05)
        } else {
            let resumed = try await waitUntil({
                engine.state == .playing && engine.currentTime > pausedAt + 0.1
            })
            XCTAssertTrue(resumed)
        }
        XCTAssertEqual(engine.currentTrack?.url, file)
        XCTAssertEqual(engine.loadEpoch, epoch)
        print("G0_HOST_INTERRUPTION_RESULT userPauses=\(userPauses) state=\(engine.state) sameEpoch=\(engine.loadEpoch == epoch)")
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    @MainActor
    private func post(
        _ type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions = []
    ) {
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: type.rawValue,
                AVAudioSessionInterruptionOptionKey: options.rawValue
            ]
        )
    }
}

final class PlaybackStatePolicyAuditTests: XCTestCase {
    @MainActor
    func testDefaultIntentAtFirstPCM() async throws {
        try await observeFirstPCM(pauseDuringProbe: false)
    }

    @MainActor
    func testExplicitPauseAtFirstPCM() async throws {
        try await observeFirstPCM(pauseDuringProbe: true)
    }

    @MainActor
    private func observeFirstPCM(pauseDuringProbe: Bool) async throws {
        let file = try G0AsyncQueueTests.fixture(seconds: 3, marker: 375)
        defer { try? FileManager.default.removeItem(at: file) }
        let endpoint = G0R15EndpointState()
        endpoint.configure(payload: try Data(contentsOf: file), range: false)
        let server = try G0R15LoopbackServer(endpoint: endpoint, delayMS: 1000)
        defer { server.stop() }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        defer { engine.stop() }
        let load = Task { @MainActor in try await engine.load(url: server.url) }
        defer { load.cancel() }

        let requested = try await waitUntil { !endpoint.snapshot().isEmpty }
        guard requested else {
            server.stop()
            _ = try? await load.value
            XCTFail("Expected a pending finite probe")
            return
        }
        let requestedDuringLoading = engine.state == .loading && engine.currentTrack?.url == server.url
        XCTAssertTrue(requestedDuringLoading)
        if pauseDuringProbe { engine.pause() }
        try await load.value
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(engine.currentTrack?.url, server.url)

        let beforePlay = try await waitUntil(seconds: 0.8) { engine.currentTime >= 0.1 }
        let stateBeforePlay = engine.state
        let requestedIntentMatches = pauseDuringProbe
            ? !beforePlay && stateBeforePlay == .paused
            : beforePlay && stateBeforePlay == .playing

        engine.play()
        let explicitPlay = try await waitUntil { engine.state == .playing && engine.currentTime >= 0.1 }
        XCTAssertTrue(explicitPlay)
        let finished = try await waitUntil { engine.state == .finished }
        XCTAssertTrue(finished)
        // Keep public state and clock advance separate in the diagnostic.
        print("G0_PLAYBACK_STATE_RESULT pauseDuringProbe=\(pauseDuringProbe) stateBeforePlay=\(stateBeforePlay) clockAdvanced=\(beforePlay) intentMatches=\(requestedIntentMatches) explicitPlay=\(explicitPlay) finished=\(finished)")
    }

    @MainActor
    private func waitUntil(seconds: Double = 5, _ predicate: () -> Bool) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }
}
