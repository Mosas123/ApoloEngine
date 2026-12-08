import XCTest
import AetherLibavformat
import AetherLibavutil

private final class G22AVIOFixture {
    let terminal: Int32
    var remaining: Int
    var calls = 0
    init(terminal: Int32, prefix: Int) {
        self.terminal = terminal
        self.remaining = prefix
    }
}

private let g22Read: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
    guard let opaque, let buffer, size > 0 else { return -5 }
    let fixture = Unmanaged<G22AVIOFixture>.fromOpaque(opaque).takeUnretainedValue()
    fixture.calls += 1
    let n = min(Int(size), fixture.remaining)
    guard n > 0 else { return fixture.terminal }
    for i in 0..<n { buffer[i] = 0x5a }
    fixture.remaining -= n
    return Int32(n)
}

final class G22AVIOReturnContractTests: XCTestCase {
    func testTerminalAndPartialReadContract() throws {
        for terminal: Int32 in [-541478725, -5, -1414092869] {
            for prefix in [0, 7] {
                let fixture = G22AVIOFixture(terminal: terminal, prefix: prefix)
                let raw = try XCTUnwrap(av_malloc(32))
                let opaque = Unmanaged.passUnretained(fixture).toOpaque()
                guard let context = avio_alloc_context(raw.assumingMemoryBound(to: UInt8.self), 32, 0, opaque, g22Read, nil, nil) else {
                    av_free(raw)
                    XCTFail("AVIO allocation failed")
                    continue
                }
                defer {
                    let buffer = context.pointee.buffer
                    var owned: UnsafeMutablePointer<AVIOContext>? = context
                    avio_context_free(&owned)
                    av_free(buffer)
                }
                var bytes = [UInt8](repeating: 0, count: 16)
                let first = bytes.withUnsafeMutableBufferPointer { avio_read(context, $0.baseAddress, 16) }
                let firstCalls = fixture.calls
                let error = context.pointee.error
                let eof = context.pointee.eof_reached
                let second = bytes.withUnsafeMutableBufferPointer { avio_read(context, $0.baseAddress, 16) }
                let secondCalls = fixture.calls
                let feof = avio_feof(context)
                print("G22_AVIO terminal=\(terminal) prefix=\(prefix) first=\(first) second=\(second) error=\(error) eof=\(eof) feof=\(feof) calls=\(firstCalls)/\(secondCalls)/\(fixture.calls)")
                XCTAssertEqual(first, prefix == 0 ? terminal : Int32(prefix))
                XCTAssertEqual(error, terminal == -541478725 ? 0 : terminal)
                XCTAssertNotEqual(eof, 0)
                XCTAssertEqual(second, terminal)
                if prefix > 0 { XCTAssertEqual(Array(bytes.prefix(prefix)), Array(repeating: UInt8(0x5a), count: prefix)) }
                XCTAssertGreaterThanOrEqual(firstCalls, prefix == 0 ? 1 : 2)
                withExtendedLifetime(fixture) {}
            }
        }
    }

    // Forward seek inside the AVIO buffer must not turn a terminal read
    // into a successful position. Record the native error separately.
    func testForwardSeekAcrossTerminalContract() throws {
        for terminal: Int32 in [-541478725, -5, -1414092869] {
            for prefix in [0, 7] {
                let fixture = G22AVIOFixture(terminal: terminal, prefix: prefix)
                let raw = try XCTUnwrap(av_malloc(32))
                let opaque = Unmanaged.passUnretained(fixture).toOpaque()
                guard let context = avio_alloc_context(raw.assumingMemoryBound(to: UInt8.self), 32, 0, opaque, g22Read, nil, nil) else {
                    av_free(raw)
                    XCTFail("AVIO allocation failed")
                    continue
                }
                defer {
                    let buffer = context.pointee.buffer
                    var owned: UnsafeMutablePointer<AVIOContext>? = context
                    avio_context_free(&owned)
                    av_free(buffer)
                }
                let seek = avio_seek(context, 12, 0)
                let error = context.pointee.error
                let eof = context.pointee.eof_reached
                let seekCalls = fixture.calls
                var byte: UInt8 = 0
                let next = avio_read(context, &byte, 1)
                print("G22_AVIO_SEEK terminal=\(terminal) prefix=\(prefix) seek=\(seek) error=\(error) eof=\(eof) next=\(next) calls=\(seekCalls)/\(fixture.calls)")
                XCTAssertLessThan(seek, 0)
                XCTAssertEqual(error, terminal == -541478725 ? 0 : terminal)
                XCTAssertNotEqual(eof, 0)
                XCTAssertGreaterThanOrEqual(seekCalls, 1)
                XCTAssertLessThanOrEqual(next, 1)
                if next == 1 { XCTAssertEqual(byte, 0x5a) }
                withExtendedLifetime(fixture) {}
            }
        }
    }
}
