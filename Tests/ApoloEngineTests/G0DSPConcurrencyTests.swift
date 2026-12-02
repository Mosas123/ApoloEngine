#if G0_DSP_CONCURRENCY
import Foundation
import AudioToolbox
import XCTest
@testable import ApoloEngine

final class G0DSPConcurrencyTests: XCTestCase {
    private final class Slot: @unchecked Sendable {
        let lock=NSLock()
        var data:[Float]=[]
        func put(_ value:[Float]) { lock.lock(); data=value; lock.unlock() }
        func get()->[Float] { lock.lock(); defer{lock.unlock()}; return data }
    }
    private struct Format: Sendable {
        let rate:Double
        let planar:Bool
        var asbd:AudioStreamBasicDescription {
            var f=AudioStreamBasicDescription()
            f.mSampleRate=rate;f.mFormatID=kAudioFormatLinearPCM
            f.mFormatFlags=kAudioFormatFlagIsPacked | kAudioFormatFlagIsFloat
            if planar { f.mFormatFlags |= kAudioFormatFlagIsNonInterleaved }
            f.mFramesPerPacket=1;f.mChannelsPerFrame=2;f.mBitsPerChannel=32
            f.mBytesPerFrame=planar ? 4:8;f.mBytesPerPacket=f.mBytesPerFrame
            return f
        }
    }
    private static func signal(_ frames:Int)->[Float] {
        var result = [Float]()
        result.reserveCapacity(frames * 2)
        for i in 0..<frames {
            let left: Float = Float(i % 7 - 3) * Float(0.21)
            let right: Float = Float(i % 5 - 2) * Float(0.13)
            result.append(left)
            result.append(right)
        }
        return result
    }
    private static func same(_ a:[Float],_ b:[Float])->Bool {
        a.count==b.count && zip(a,b).allSatisfy{$0.0.bitPattern==$0.1.bitPattern}
    }
    private static func render(_ tap:AudioTapProcessor,_ f:Format,_ source:[Float])->([Float],UInt64) {
        let frames=source.count/2, planes=f.planar ? 2:1
        let size=f.planar ? frames:source.count
        let pointers=(0..<planes).map{_ in UnsafeMutablePointer<Float>.allocate(capacity:size)}
        defer{for p in pointers{p.deinitialize(count:size);p.deallocate()}}
        for p in 0..<planes {
            for i in 0..<size { pointers[p].advanced(by:i).initialize(to:f.planar ? source[i*2+p]:source[i]) }
        }
        let abl=AudioBufferList.allocate(maximumBuffers:planes)
        defer{abl.unsafeMutablePointer.deallocate()}
        abl.unsafeMutablePointer.pointee.mNumberBuffers=UInt32(planes)
        for p in 0..<planes {
            abl[p]=AudioBuffer(mNumberChannels:f.planar ? 1:2,mDataByteSize:UInt32(size*4),mData:UnsafeMutableRawPointer(pointers[p]))
        }
        let t=DispatchTime.now().uptimeNanoseconds
        tap.process(bufferList:abl.unsafeMutablePointer,frames:frames)
        let ns=DispatchTime.now().uptimeNanoseconds-t
        let output=(0..<source.count).map{i in f.planar ? pointers[i%2][i/2]:pointers[0][i]}
        return (output,ns)
    }
    private static func direct(_ chain:AudioProcessingChain,_ input:[Float])->[Float] {
        var pcm=input
        pcm.withUnsafeMutableBufferPointer{chain.process(interleaved:$0.baseAddress!,frames:$0.count/2)}
        return pcm
    }
    private func controlled(_ planar:Bool,_ reprepare:Bool) throws {
        let old=Format(rate:48000,planar:planar)
        let new=reprepare ? Format(rate:96000,planar:!planar):old
        let a=EqualizerSettings(bandsDB:[6,-3,4,-6,3],preampDB:3)
        let b=EqualizerSettings(bandsDB:[-4,2,-3,5,-2],preampDB:-3)
        let tap=AudioTapProcessor(equalizer:a,limiterEnabled:true,trackGainDB:2)
        tap.prepare(format:old.asbd)
        let source=Self.signal(257)
        let ref=AudioProcessingChain(sampleRate:old.rate,channels:2,settings:a,limiterEnabled:true,trackGainDB:2)
        XCTAssertTrue(Self.same(Self.render(tap,old,source).0,Self.direct(ref,source)))
        let expectedHeld=Self.direct(ref,source)
        let entered=DispatchSemaphore(value:0), resume=DispatchSemaphore(value:0), finished=DispatchSemaphore(value:0)
        let slot=Slot()
        // This hook is set before the worker launch and removed only after join.
        tap.g0AfterSnapshot = { entered.signal(); resume.wait() }
        DispatchQueue.global(qos:.userInitiated).async {
            slot.put(Self.render(tap,old,source).0);finished.signal()
        }
        guard entered.wait(timeout:.now()+10) == .success else {
            resume.signal(); _=finished.wait(timeout:.now()+10)
            XCTFail("snapshot barrier not reached");return
        }
        // Old state is retained by an in-flight render after releasing the lock.
        // Update must return before releasing that render.
        tap.update(equalizer:b,limiterEnabled:false,trackGainDB:-2)
        if reprepare { tap.prepare(format:new.asbd) }
        resume.signal()
        guard finished.wait(timeout:.now()+10) == .success else { XCTFail("held render did not return");return }
        tap.g0AfterSnapshot=nil
        let held=slot.get()
        let fresh=AudioProcessingChain(sampleRate:new.rate,channels:2,settings:b,limiterEnabled:false,trackGainDB:-2)
        let next=Self.render(tap,new,source).0
        XCTAssertTrue(Self.same(held,expectedHeld),"old snapshot must retain filter and limiter history")
        XCTAssertTrue(Self.same(next,Self.direct(fresh,source)),"next buffer must use newly built chain")
        XCTAssertTrue(held.allSatisfy{$0.isFinite} && next.allSatisfy{$0.isFinite})
        print("G0_DSP_CONCURRENT_CONTROL planar=\(planar) reprepare=\(reprepare) oldExact=\(Self.same(held,expectedHeld)) nextFinite=\(next.allSatisfy{$0.isFinite}) scalars=\(held.count+next.count)")
    }
    private func stress(_ planar:Bool) throws {
        let f=Format(rate:48000,planar:planar)
        let tap=AudioTapProcessor(equalizer:.flat,limiterEnabled:false,trackGainDB:-6)
        tap.prepare(format:f.asbd)
        let src=Self.signal(256)
        let a=src.map{$0*Float(pow(10.0,-6.0/20))}
        let b=src.map{$0*Float(pow(10.0,6.0/20))}
        let ready=DispatchSemaphore(value:0),go=DispatchSemaphore(value:0),done=DispatchSemaphore(value:0)
        let count=2048
        DispatchQueue.global(qos:.userInitiated).async {
            ready.signal();go.wait()
            for i in 0..<count {
                tap.update(equalizer:.flat,limiterEnabled:false,trackGainDB:i%2==0 ? 6:-6)
                if i%8==0 { tap.prepare(format:f.asbd) }
            }
            done.signal()
        }
        guard ready.wait(timeout:.now()+10) == .success else { go.signal();XCTFail("writer not ready");return }
        go.signal()
        var times:[UInt64]=[], observedA=0,observedB=0,mixed=0
        for _ in 0..<count {
            let (pcm,ns)=Self.render(tap,f,src)
            times.append(ns)
            if Self.same(pcm,a) { observedA+=1 }
            else if Self.same(pcm,b) { observedB+=1 }
            else { mixed+=1 }
        }
        guard done.wait(timeout:.now()+15) == .success else { XCTFail("writer timeout");return }
        XCTAssertEqual(mixed,0)
        XCTAssertEqual(observedA+observedB,count)
        // The final explicit B update is a post-stress liveness control.
        tap.update(equalizer:.flat,limiterEnabled:false,trackGainDB:6)
        XCTAssertTrue(Self.same(Self.render(tap,f,src).0,b))
        let ordered=times.sorted()
        func percentile(_ p:Double)->UInt64 { ordered[Int(ceil(p*Double(count)))-1] }
        let over=times.filter{Double($0)>256.0/48000.0*1e9}.count
        print("G0_DSP_CONCURRENT_STRESS planar=\(planar) renders=\(count) updates=\(count) prepares=\(count/8) exactA=\(observedA) exactB=\(observedB) mixed=\(mixed) p95NS=\(percentile(0.95)) p99NS=\(percentile(0.99)) maxNS=\(ordered.last!) nominalOver=\(over)")
    }
    func testSnapshotAndStress() throws {
        let block=ProcessInfo.processInfo.environment["APOLO_G0_DSP_BLOCK"] ?? ""
        XCTAssertTrue(block=="1" || block=="2")
        for planar in (block=="1" ? [false,true]:[true,false]) {
            for reprepare in (block=="1" ? [false,true]:[true,false]) {
                try controlled(planar,reprepare)
            }
            try stress(planar)
        }
        print("G0_DSP_CONCURRENT_SUMMARY block=\(block) controls=4 renders=4096 updates=4096 prepares=512")
    }
}
#endif
