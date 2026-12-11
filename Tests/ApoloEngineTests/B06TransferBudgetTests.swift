import XCTest
@testable import ApoloEngine

final class B06TransferBudgetTests: XCTestCase {
    func testReserveReleaseAndDeny() {
        let budget = B06TransferBudget(limit: 8 << 20)
        XCTAssertTrue(budget.reserve(4 << 20))
        XCTAssertTrue(budget.reserve(4 << 20))
        XCTAssertFalse(budget.reserve(1))

        var snapshot = budget.snapshot()
        XCTAssertEqual(snapshot.used, 8 << 20)
        XCTAssertEqual(snapshot.peak, 8 << 20)
        XCTAssertEqual(snapshot.denied, 1)

        budget.release(4 << 20)
        snapshot = budget.snapshot()
        XCTAssertEqual(snapshot.used, 4 << 20)
        XCTAssertTrue(budget.reserve(4 << 20))

        budget.release(8 << 20)
        XCTAssertEqual(budget.snapshot().used, 0)
    }
}
