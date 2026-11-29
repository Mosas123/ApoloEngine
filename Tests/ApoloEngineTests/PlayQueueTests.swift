import XCTest
@testable import ApoloEngine

final class PlayQueueTests: XCTestCase {
    private func track(_ name: String) -> ApoloTrack {
        ApoloTrack(url: URL(fileURLWithPath: "/tmp/\(name).mp3"))
    }

    func testAdvanceAndPrevious() {
        var queue = PlayQueue()
        let a = track("a")
        let b = track("b")
        let c = track("c")

        queue.start(a)
        queue.enqueue(b)
        queue.enqueue(c)

        XCTAssertEqual(queue.current, a)
        XCTAssertEqual(queue.upcoming, [b, c])

        XCTAssertEqual(queue.advance(), b)
        XCTAssertEqual(queue.history, [a])

        XCTAssertEqual(queue.advance(), c)
        XCTAssertEqual(queue.history, [a, b])

        XCTAssertEqual(queue.previous(), b)
        XCTAssertEqual(queue.upcoming, [c])
        XCTAssertEqual(queue.history, [a])

        XCTAssertEqual(queue.previous(), a)
        XCTAssertEqual(queue.upcoming, [b, c])
        XCTAssertNil(queue.previous())
    }

    func testConsumeKeepsHistory() {
        var queue = PlayQueue()
        let a = track("a")
        let b = track("b")

        queue.start(a)
        queue.enqueue(b)

        XCTAssertTrue(queue.consume(b))
        XCTAssertEqual(queue.current, b)
        XCTAssertTrue(queue.upcoming.isEmpty)
        XCTAssertEqual(queue.history, [a])

        XCTAssertFalse(queue.consume(track("z")))
    }

    func testReplaceUpdatesQueuedTrack() {
        var queue = PlayQueue()
        let a = track("a")
        queue.enqueue(a)

        var updated = a
        updated.replayGainDB = -7
        updated.effectiveGainDB = 3

        XCTAssertTrue(queue.replace(a, with: updated))
        XCTAssertEqual(queue.upcoming.first?.replayGainDB, -7)
        XCTAssertEqual(queue.upcoming.first?.effectiveGainDB, 3)
    }

    func testTrackEqualityIgnoresProbedFields() {
        let a = track("a")
        var b = a
        b.replayGainDB = -7
        b.effectiveGainDB = 3
        XCTAssertEqual(a, b)
    }

    func testManualAdvanceConservesOrderAndDuplicateOccurrences() {
        let a = track("a")
        let b = track("b")
        let c = track("c")
        let orders = [[a, a, b], [a, b, a], [b, a, a], [a, a, a], [a, b, c]]

        for order in orders {
            var queue = PlayQueue()
            queue.start(c)
            for item in order {
                queue.enqueue(item)
            }
            for index in order.indices {
                XCTAssertEqual(queue.advance(), order[index])
                XCTAssertEqual(queue.history, [c] + Array(order.prefix(index)))
                XCTAssertEqual(queue.upcoming, Array(order.dropFirst(index + 1)))
            }
            XCTAssertNil(queue.advance())
            for index in order.indices.reversed() {
                let expected = index == 0 ? c : order[index - 1]
                XCTAssertEqual(queue.previous(), expected)
                XCTAssertEqual(queue.upcoming, Array(order.dropFirst(index)))
            }
            XCTAssertNil(queue.previous())
        }
    }

    func testHostCallbackOrderAndDuplicateIdentityAudit() {
        let playing = track("playing")
        let first = track("first")
        let second = track("second")
        var observations: [String] = []

        for callbacks in [[first, second], [second, first], [first, first], [second, second]] {
            var queue = PlayQueue()
            queue.start(playing)
            for item in [first, second, first] {
                queue.enqueue(item)
            }
            var accepted = 0
            var nonHead = 0
            var currentIdentity = 0
            for callback in callbacks {
                let before = queue.upcoming
                let active = queue.current
                let consumed = queue.consume(callback)
                accepted += consumed ? 1 : 0
                if consumed && before.first != callback { nonHead += 1 }
                if consumed && active == callback { currentIdentity += 1 }
            }
            observations.append("accepted=\(accepted) nonHead=\(nonHead) currentIdentity=\(currentIdentity)")
            if callbacks == [first, second] {
                XCTAssertEqual(queue.current, second)
                XCTAssertEqual(queue.upcoming, [first])
                XCTAssertEqual(queue.history, [playing, first])
            }
        }

        // Record ambiguous value-level callbacks as evidence. Their desired
        // policy depends on the actual host, epoch and reservation contract.
        print("G0_QUEUE_ORDER_CALLBACKS " + observations.joined(separator: " | "))
    }

    func testClearEmptiesEverything() {
        var queue = PlayQueue()
        queue.start(track("a"))
        queue.enqueue(track("b"))
        queue.clear()

        XCTAssertNil(queue.current)
        XCTAssertTrue(queue.upcoming.isEmpty)
        XCTAssertTrue(queue.history.isEmpty)
    }
}
