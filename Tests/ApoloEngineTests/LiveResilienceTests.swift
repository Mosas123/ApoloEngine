import Foundation
import Network
import XCTest
@testable import ApoloEngine

final class LiveResilienceTests: XCTestCase {
    func testDecoderCallbacksAreFencedByEpochAndRoute() {
        let current: UInt64 = 42
        XCTAssertTrue(ApoloEngine.acceptsDecoderCallback(
            callbackEpoch: current,
            engineEpoch: current,
            route: .libavcodec
        ))
        XCTAssertFalse(ApoloEngine.acceptsDecoderCallback(
            callbackEpoch: current - 1,
            engineEpoch: current,
            route: .libavcodec
        ))
        XCTAssertFalse(ApoloEngine.acceptsDecoderCallback(
            callbackEpoch: current,
            engineEpoch: current,
            route: .avPlayer
        ))
        // loadEpoch is wrapping; an old event from the previous epoch cannot
        // be attributed to a fresh session at zero.
        XCTAssertFalse(ApoloEngine.acceptsDecoderCallback(
            callbackEpoch: UInt64.max,
            engineEpoch: 0,
            route: .libavcodec
        ))
    }

    func testRetryBudgetResetsOnlyAfter60SecondsOfPlaying() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertFalse(LiveRetryPolicy.shouldResetBudget(
            playingSince: nil, now: now
        ))
        XCTAssertFalse(LiveRetryPolicy.shouldResetBudget(
            playingSince: now.addingTimeInterval(-59.9), now: now
        ))
        XCTAssertTrue(LiveRetryPolicy.shouldResetBudget(
            playingSince: now.addingTimeInterval(-60), now: now
        ))
        XCTAssertTrue(LiveRetryPolicy.shouldResetBudget(
            playingSince: now.addingTimeInterval(-600), now: now
        ))
        for attempt in 1...5 {
            XCTAssertEqual(
                LiveRetryPolicy.delay(forAttempt: attempt),
                attempt <= 3 ? TimeInterval(1 << (attempt - 1)) : nil
            )
        }
    }

    func testSeveralMegabytesThroughFixedSizeRingKeepOrder() {
        let buffer = LiveAudioBuffer(capacity: 4_096)
        var expected = [UInt8]()
        var totalWritten = 0
        var totalRead = 0

        func consume(_ wanted: Int) {
            let amount = min(wanted, buffer.bufferedBytes)
            guard amount > 0 else { return }
            var bytes = [UInt8](repeating: 0, count: amount)
            let count = bytes.withUnsafeMutableBufferPointer {
                buffer.read(into: $0.baseAddress!, count: amount, timeout: 0)
            }
            XCTAssertEqual(count, amount)
            XCTAssertEqual(bytes, Array(expected.prefix(amount)))
            expected.removeFirst(amount)
            totalRead += count
        }

        // More than 3 MiB of traffic over a 4 KiB ring. No fixture/network
        // responses or unbounded arrays need to be retained by the engine.
        for index in 0..<12_000 {
            let size = 96 + ((index * 37) % 512)
            let payload = (0..<size).map {
                UInt8(truncatingIfNeeded: index + $0)
            }
            while buffer.bufferedBytes + size > buffer.capacity {
                consume(67 + (index % 241))
            }
            XCTAssertTrue(buffer.append(Data(payload)))
            expected.append(contentsOf: payload)
            totalWritten += size
            if index.isMultiple(of: 3) {
                consume(1 + ((index * 7) % 421))
            }
            XCTAssertLessThanOrEqual(buffer.bufferedBytes, buffer.capacity)
            XCTAssertEqual(buffer.bufferedBytes, expected.count)
        }
        while buffer.bufferedBytes > 0 { consume(257) }
        XCTAssertGreaterThan(totalWritten, 3 * 1_024 * 1_024)
        XCTAssertEqual(totalWritten, totalRead)
        XCTAssertTrue(expected.isEmpty)
        XCTAssertEqual(buffer.bufferedBytes, 0)
        XCTAssertEqual(buffer.capacity, 4_096)
        buffer.close()
    }

    func testActualLibavHostLoadsWithItsAssignedEpoch() throws {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "tone", withExtension: "flac",
            subdirectory: "Fixtures"
        ))
        let started = expectation(description: "loading callback with epoch")
        let host = LibavcodecAudioHost(
            onState: { state, epoch in
                if state == .loading && epoch == 71 { started.fulfill() }
            },
            onTime: { _, _ in },
            onTrackChange: { _, _ in }
        )
        host.load(url: url, httpHeaders: [:], epoch: 71)
        wait(for: [started], timeout: 8)
        host.stop()
    }

    func testPlaybackLivenessRequiresPCMIntentAndStarted() {
        XCTAssertFalse(PlaybackLivenessPolicy.shouldPublishPlaying(
            hasPCM: false, wantsPlay: true, started: false
        ))
        XCTAssertFalse(PlaybackLivenessPolicy.shouldPublishPlaying(
            hasPCM: true, wantsPlay: false, started: true
        ))
        XCTAssertFalse(PlaybackLivenessPolicy.shouldPublishPlaying(
            hasPCM: true, wantsPlay: true, started: false
        ))
        XCTAssertFalse(PlaybackLivenessPolicy.shouldPublishPlaying(
            hasPCM: false, wantsPlay: false, started: false
        ))
        XCTAssertTrue(PlaybackLivenessPolicy.shouldPublishPlaying(
            hasPCM: true, wantsPlay: true, started: true
        ))
    }

    func testPlayBeforeFirstPCMDoesNotPublishPlaying() throws {
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle.module.url(
            forResource: "tone", withExtension: "flac",
            subdirectory: "Fixtures"
        )))
        let server = try B01DelayedHTTPServer(payload: fixture)
        defer { server.stop() }
        let probe = LiveStateProbe()
        let playing = expectation(description: "playing after PCM")
        let host = LibavcodecAudioHost(
            onState: { state, _ in
                let event = probe.consume(state)
                if event.playing { playing.fulfill() }
            },
            onTime: { _, _ in },
            onTrackChange: { _, _ in }
        )
        host.load(url: server.url, httpHeaders: [:], epoch: 91)
        host.play()

        let window = expectation(description: "pre-PCM window")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { window.fulfill() }
        wait(for: [window], timeout: 2)
        XCTAssertFalse(probe.sawPlaying, "Playing must wait for PCM")

        server.release()
        wait(for: [playing], timeout: 8)
        host.stop()
    }

    func testStopPublishesIdleAndSuppressesLatePlaying() throws {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "tone", withExtension: "flac",
            subdirectory: "Fixtures"
        ))
        let loading = expectation(description: "loading")
        let playing = expectation(description: "playing")
        let idle = expectation(description: "idle after stop")
        let probe = LiveStateProbe()

        let host = LibavcodecAudioHost(
            onState: { state, _ in
                let event = probe.consume(state)
                if event.loading { loading.fulfill() }
                if event.playing { playing.fulfill() }
                if event.idle { idle.fulfill() }
            },
            onTime: { _, _ in },
            onTrackChange: { _, _ in }
        )
        host.load(url: url, httpHeaders: [:], epoch: 81)
        wait(for: [loading], timeout: 8)
        host.play()
        wait(for: [playing], timeout: 8)
        host.stop()
        wait(for: [idle], timeout: 8)

        let settle = expectation(description: "late callback window")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settle.fulfill() }
        wait(for: [settle], timeout: 2)

        XCTAssertFalse(probe.sawLatePlaying, "Stop must fence late playing publications")
    }
}

private final class LiveStateProbe: @unchecked Sendable {
    struct Event {
        let loading: Bool
        let playing: Bool
        let idle: Bool
    }

    private let lock = NSLock()
    private var loadingFulfilled = false
    private var playingFulfilled = false
    private var idleFulfilled = false
    private var idleSeen = false
    private var latePlaying = false
    private var playingObserved = false

    func consume(_ state: PlaybackState) -> Event {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .loading:
            let first = !loadingFulfilled
            loadingFulfilled = true
            return Event(loading: first, playing: false, idle: false)
        case .playing:
            playingObserved = true
            if idleSeen {
                latePlaying = true
                return Event(loading: false, playing: false, idle: false)
            }
            let first = !playingFulfilled
            playingFulfilled = true
            return Event(loading: false, playing: first, idle: false)
        case .idle:
            let first = !idleFulfilled
            idleFulfilled = true
            idleSeen = true
            return Event(loading: false, playing: false, idle: first)
        default:
            return Event(loading: false, playing: false, idle: false)
        }
    }

    var sawLatePlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latePlaying
    }

    var sawPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return playingObserved
    }
}

private final class B01DelayedHTTPServer: @unchecked Sendable {
    private(set) var url: URL
    private let releaseGate = DispatchSemaphore(value: 0)
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ApoloEngineTests.B01DelayedHTTP")
    private let connections = B01Connections()

    init(payload: Data) throws {
        url = URL(string: "http://127.0.0.1")!
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.add(connection)
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { _, _, _, _ in
                    let headers = "HTTP/1.1 200 OK\r\n"
                        + "Content-Length: \(payload.count)\r\n"
                        + "Content-Type: audio/flac\r\n"
                        + "Connection: close\r\n\r\n"
                    connection.send(content: Data(headers.utf8), completion: .contentProcessed { _ in
                        self.queue.async {
                            self.releaseGate.wait()
                            connection.send(
                                content: payload,
                                contentContext: .finalMessage,
                                isComplete: true,
                                completion: .contentProcessed { _ in }
                            )
                        }
                    })
                }
            }
            connection.start(queue: self.queue)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success,
              let port = listener.port?.rawValue,
              let url = URL(string: "http://127.0.0.1:\(port)/tone.flac") else {
            listener.cancel()
            throw NSError(domain: "B01DelayedHTTPServer", code: 1)
        }
        self.url = url
    }

    func release() { releaseGate.signal() }

    func stop() {
        releaseGate.signal()
        listener.cancel()
        connections.cancel()
    }
}

private final class B01Connections: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [NWConnection] = []

    func add(_ connection: NWConnection) {
        lock.lock()
        values.append(connection)
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let snapshot = values
        values.removeAll()
        lock.unlock()
        snapshot.forEach { $0.cancel() }
    }
}

