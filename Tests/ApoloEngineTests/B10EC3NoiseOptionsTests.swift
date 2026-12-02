import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import Darwin
import Foundation
import XCTest

// Codec-only experiment: one demux pass, identical packet pointers fed to
// independent decoder contexts. No seek, SWR, DSP, renderer or seek ramp.
final class B10EC3NoiseOptionsTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_NOISE_OPTIONS"] == "1")
    }
    func testStereo() throws { try audit("Audio_ID_2ch_128kbps_ddp", channels:2) }
    func testSurround() throws { try audit("Audio_ID_6ch_256kbps_ddp", channels:6) }

    private enum AuditError: Error { case invalid }
    private final class Decoder {
        var context: UnsafeMutablePointer<AVCodecContext>?
        var frame: UnsafeMutablePointer<AVFrame>?
        init(_ params: UnsafeMutablePointer<AVCodecParameters>, noise: Int64) throws {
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
            do { try setNoise(noise) } catch {
                av_frame_free(&frame)
                avcodec_free_context(&self.context)
                throw error
            }
        }
        deinit { av_frame_free(&frame); avcodec_free_context(&context) }
        func flush() { avcodec_flush_buffers(context) }
        func options() throws -> (noise:Int64,drc:Double) {
            guard let context, let priv=context.pointee.priv_data else { throw AuditError.invalid }
            var noise:Int64 = -1
            var drc = -1.0
            guard av_opt_get_int(priv,"cons_noisegen",0,&noise)==0,
                  av_opt_get_double(priv,"drc_scale",0,&drc)==0,
                  (noise==0 || noise==1),drc.isFinite else { throw AuditError.invalid }
            return (noise,drc)
        }
        func setNoise(_ value:Int64) throws {
            guard let context, let priv=context.pointee.priv_data,
                  av_opt_set_int(priv,"cons_noisegen",value,0)==0,
                  try options().noise==value else { throw AuditError.invalid }
        }
        func setDRC(_ value:Double) throws {
            guard let context, let priv=context.pointee.priv_data,
                  av_opt_set_double(priv,"drc_scale",value,0)==0,
                  try options().drc==value else { throw AuditError.invalid }
        }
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
        let noise:Int64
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
            let references=[try Decoder(params,noise:0),try Decoder(params,noise:1)]
            let controls=[try Decoder(params,noise:0),try Decoder(params,noise:1)]
            var arms=[Arm]()
            let modes:[(String,Int64)] = [("fresh_default",0),("fresh_consistent",1),
                ("flush_default",0),("flush_drc",0),("flush_lost",1),("flush_noise",1),("flush_both",1)]
            for (mode,noise) in modes {
                for pre in [0,1] {
                    arms.append(Arm(mode:mode,pre:pre,noise:noise,decoder:try Decoder(params,noise:noise)))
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
                var refFrames=[[Float]]()
                for i in 0..<2 {
                    let ref=try references[i].feed(pkt,channels:channels)
                    let ctl=try controls[i].feed(pkt,channels:channels)
                    XCTAssertTrue(zip(ref,ctl).allSatisfy { $0.0.bitPattern == $0.1.bitPattern })
                    refFrames.append(ref)
                }
                for arm in arms {
                    if arm.mode.hasPrefix("flush") && ordinal<16 {
                        _=try arm.decoder.feed(pkt,channels:channels)
                    }
                    if ordinal==target-arm.pre {
                        let before=try arm.decoder.options()
                        XCTAssertEqual(before.noise,arm.noise)
                        XCTAssertEqual(before.drc,1)
                        if arm.mode.hasPrefix("flush") { arm.decoder.flush() }
                        let after=try arm.decoder.options()
                        if arm.mode=="flush_drc" || arm.mode=="flush_both" { try arm.decoder.setDRC(before.drc) }
                        if arm.mode=="flush_noise" || arm.mode=="flush_both" { try arm.decoder.setNoise(before.noise) }
                        let applied=try arm.decoder.options()
                        print("G0_B10_NOISE_OPTIONS name=\(name) target=\(target) mode=\(arm.mode) pre=\(arm.pre) noiseBefore=\(before.noise) noiseAfter=\(after.noise) noiseApplied=\(applied.noise) drcBefore=\(before.drc) drcAfter=\(after.drc) drcApplied=\(applied.drc)")
                    }
                    if ordinal>=target-arm.pre {
                        let ref=refFrames[Int(arm.noise)]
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
                            print("G0_B10_NOISE_PCM name=\(name) target=\(target) mode=\(arm.mode) pre=\(arm.pre) offset=\(ordinal-target) samples=\(ref.count) different=\(different) max=\(maxError) rms=\(rms) refRMS=\(refRMS)")
                            comparisons+=1
                        }
                    }
                }
                ordinal+=1
            }
            XCTAssertEqual(comparisons,84)
            print("G0_B10_NOISE_CONTROL name=\(name) target=\(target) packets=\(ordinal) comparisons=\(comparisons)")
        }
    }
}
