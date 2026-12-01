# Runner-only; apply to unchanged AudioDecoder source. Strict selectors.
import json
from pathlib import Path
p=Path("Sources/ApoloEngine/AudioDecoder.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"                    _ = avcodec_send_packet(codecContext, nil)","next":"                    _ = B05PacketSeam.shared.send(codecContext, nil, attempt: 1)"},{"old":"        let first = avcodec_send_packet(context, packet)","next":"        B05PacketSeam.shared.begin(packet)\n        let first = B05PacketSeam.shared.send(context, packet, attempt: 1)"},{"old":"        let second = avcodec_send_packet(context, packet)","next":"        let second = B05PacketSeam.shared.send(context, packet, attempt: 2)"},{"old":"            let accepted = send(packet, to: codecContext)\n            av_packet_unref(packet)","next":"            let accepted = send(packet, to: codecContext)\n            B05PacketSeam.shared.release(packet, accepted: accepted)\n            av_packet_unref(packet)"},{"old":"                    let accepted = send(packet, to: codecContext)\n                    av_packet_unref(packet)","next":"                    let accepted = send(packet, to: codecContext)\n                    B05PacketSeam.shared.release(packet, accepted: accepted)\n                    av_packet_unref(packet)"},{"old":"        while avcodec_receive_frame(context, frame) >= 0 {","next":"        while B05PacketSeam.shared.receive(context, frame) >= 0 {"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s+r'''
// Runner-only fault seam. The owning decoder and test use one serial caller.
// Injected negative results bypass the C call; never claim a natural FFmpeg failure.
final class B05PacketSeam: @unchecked Sendable {
    static let shared = B05PacketSeam()
    private var mode = "Control"
    private var packetID = 0
    private var receiveInjected = false
    private var flushing = false
    private var events: [[String: Any]] = []
    private let again = -Int32(EAGAIN)
    private let fatal: Int32 = -1_094_995_529
    private let eof: Int32 = -541_478_725
    func configure(_ value: String) {
        mode = value; packetID = 0; receiveInjected = false
        flushing = false; events = []
    }
    func snapshot() -> [[String: Any]] { events }
    private func fingerprint(_ packet: UnsafePointer<AVPacket>) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        if let bytes = packet.pointee.data, packet.pointee.size > 0 {
            for i in 0..<Int(packet.pointee.size) { hash = (hash ^ UInt64(bytes[i])) &* 1_099_511_628_211 }
        }
        return String(hash, radix: 16)
    }
    func begin(_ packet: UnsafePointer<AVPacket>) {
        packetID += 1; flushing = false
        events.append(["kind":"packet","id":packetID,"size":Int(packet.pointee.size),
                       "pts":packet.pointee.pts,"fingerprint":fingerprint(packet)])
    }
    func send(_ context: UnsafeMutablePointer<AVCodecContext>, _ packet: UnsafePointer<AVPacket>?, attempt: Int) -> Int32 {
        var fault: Int32?
        if packet == nil {
            flushing = true
            if mode == "FlushAgain" { fault = again }
            if mode == "FlushFatal" { fault = fatal }
        } else if packetID == 2 {
            if mode == "SendAgainTwice" || (mode == "SendAgainOnce" && attempt == 1) { fault = again }
            if mode == "SendFatalTwice" || (mode == "SendFatalOnce" && attempt == 1) { fault = fatal }
        }
        let result = fault ?? avcodec_send_packet(context, packet)
        events.append(["kind":packet == nil ? "flushSend":"send","id":packetID,
                       "attempt":attempt,"result":Int(result),"injected":fault != nil,
                       "fingerprint":packet.map { fingerprint($0) } ?? "nil"])
        return result
    }
    func receive(_ context: UnsafeMutablePointer<AVCodecContext>, _ frame: UnsafeMutablePointer<AVFrame>) -> Int32 {
        var fault: Int32?
        if !flushing && packetID == 2 && !receiveInjected {
            if mode == "ReceiveFatal" { fault = fatal }
            if mode == "ReceiveEOF" { fault = eof }
            if fault != nil { receiveInjected = true }
        }
        let result = fault ?? avcodec_receive_frame(context, frame)
        events.append(["kind":"receive","id":packetID,"flushing":flushing,
                       "result":Int(result),"injected":fault != nil,
                       "samples":result >= 0 ? Int(frame.pointee.nb_samples):0])
        return result
    }
    func release(_ packet: UnsafePointer<AVPacket>, accepted: Bool) {
        events.append(["kind":"release","id":packetID,"accepted":accepted,"fingerprint":fingerprint(packet)])
    }
}
''')
