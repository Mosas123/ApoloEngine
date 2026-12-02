import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Darwin
import Foundation
import XCTest

// Codec-only experiment: one demux pass, identical packet pointers fed to
// independent decoder contexts. No seek, SWR, DSP, renderer or seek ramp.
final class B10EC3CodecHistoryTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_CODEC_HISTORY"] == "1")
    }
    func testStereo() throws { try audit("Audio_ID_2ch_128kbps_ddp", channels:2) }
    func testSurround() throws { try audit("Audio_ID_6ch_256kbps_ddp", channels:6) }

    private enum AuditError: Error { case invalid }
    private final class Decoder {
        var context: UnsafeMutablePointer<AVCodecContext>?
        var frame: UnsafeMutablePointer<AVFrame>?
        init(_ params: UnsafeMutablePointer<AVCodecParameters>) throws {
            guard let codec=avcodec_find_decoder(params.pointee.codec_id) else { throw AuditError.invalid }
            context=avcodec_alloc_context3(codec)
            frame=av_frame_alloc()
            guard let context,frame != nil,
                  avcodec_parameters_to_context(context,params)>=0,
                  avcodec_open2(context,codec,nil)>=0 else {
                av_frame_free(&frame)
                avcodec_free_context(&self.context)
                throw AuditError.invalid
            }
        }
        deinit { av_frame_free(&frame); avcodec_free_context(&context) }
        func flush() { avcodec_flush_buffers(context) }
        func feed(_ packet: UnsafeMutablePointer<AVPacket>, channels:Int) throws -> [Float] {
            guard let context,let frame, avcodec_send_packet(context,packet)==0,
                  avcodec_receive_frame(context,frame)==0 else { throw AuditError.invalid }
            defer { av_frame_unref(frame) }
            guard frame.pointee.format==Int32(AV_SAMPLE_FMT_FLTP.rawValue),
                  frame.pointee.nb_samples==1536,
                  frame.pointee.sample_rate==48000,
                  frame.pointee.ch_layout.nb_channels==Int32(channels),
                  let planes=frame.pointee.extended_data else { throw AuditError.invalid }
            var samples=[Float]()
            samples.reserveCapacity(channels*1536)
            for channel in 0..<channels {
                guard let bytes=planes[channel] else { throw AuditError.invalid }
                let floats=UnsafeRawPointer(bytes).assumingMemoryBound(to:Float.self)
                samples.append(contentsOf:UnsafeBufferPointer(start:floats,count:1536))
            }
            guard samples.allSatisfy({ $0.isFinite }) else { throw AuditError.invalid }
            av_frame_unref(frame)
            // Explicitly require exactly one output frame per input packet.
            guard avcodec_receive_frame(context,frame) == -Int32(EAGAIN) else { throw AuditError.invalid }
            return samples
        }
    }
    private struct Arm {
        let mode:String
        let pre:Int
        let decoder:Decoder
    }
    private func audit(_ name:String,channels:Int) throws {
        let url=try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:"ec3",subdirectory:"Fixtures/G0Dolby"))
        for target in [500,994] {
            var format: UnsafeMutablePointer<AVFormatContext>?
            let opened=url.path.withCString { avformat_open_input(&format,$0,nil,nil) }
            defer { avformat_close_input(&format) }
            guard opened>=0,let ctx=format,avformat_find_stream_info(ctx,nil)>=0 else { throw AuditError.invalid }
            let streamIndex=av_find_best_stream(ctx,AVMEDIA_TYPE_AUDIO,-1,-1,nil,0)
            guard streamIndex>=0, let stream=ctx.pointee.streams[Int(streamIndex)],
                  let params=stream.pointee.codecpar,params.pointee.codec_id==AV_CODEC_ID_EAC3 else { throw AuditError.invalid }
            let reference=try Decoder(params)
            let control=try Decoder(params)
            var arms=[Arm]()
            for mode in ["fresh","flush"] {
                for pre in [0,1,2,4,8,16] {
                    arms.append(Arm(mode:mode,pre:pre,decoder:try Decoder(params)))
                }
            }
            var packet=av_packet_alloc()
            defer { av_packet_free(&packet) }
            guard let pkt=packet else { throw AuditError.invalid }
            var ordinal=0
            var comparisons=0
            while ordinal<target+6 {
                guard av_read_frame(ctx,pkt)>=0 else { throw AuditError.invalid }
                defer { av_packet_unref(pkt) }
                guard pkt.pointee.stream_index==streamIndex else { continue }
                let ref=try reference.feed(pkt,channels:channels)
                let ctl=try control.feed(pkt,channels:channels)
                XCTAssertTrue(zip(ref,ctl).allSatisfy { $0.0.bitPattern == $0.1.bitPattern })
                for arm in arms {
                    if arm.mode=="flush" && ordinal<16 {
                        _=try arm.decoder.feed(pkt,channels:channels)
                    }
                    if ordinal==target-arm.pre && arm.mode=="flush" { arm.decoder.flush() }
                    if ordinal>=target-arm.pre {
                        let got=try arm.decoder.feed(pkt,channels:channels)
                        if ordinal>=target {
                            var different=0
                            var maxError=0.0
                            var squared=0.0
                            var referenceSquared=0.0
                            for (a,b) in zip(got,ref) {
                                if a.bitPattern != b.bitPattern { different+=1 }
                                let d=Double(a)-Double(b)
                                maxError=max(maxError,abs(d))
                                squared+=d*d
                                referenceSquared+=Double(b)*Double(b)
                            }
                            let rms=sqrt(squared/Double(ref.count))
                            let refRMS=sqrt(referenceSquared/Double(ref.count))
                            print("G0_B10_CODEC_HISTORY name=\(name) target=\(target) mode=\(arm.mode) pre=\(arm.pre) offset=\(ordinal-target) samples=\(ref.count) different=\(different) max=\(maxError) rms=\(rms) refRMS=\(refRMS)")
                            comparisons+=1
                        }
                    }
                }
                ordinal+=1
            }
            XCTAssertEqual(comparisons,72)
            print("G0_B10_CODEC_CONTROL name=\(name) target=\(target) packets=\(ordinal) comparisons=\(comparisons)")
        }
    }
}
