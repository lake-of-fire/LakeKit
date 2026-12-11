import XCTest
@testable import LakeKit

final class BackgroundWorkerTests: XCTestCase {
    func testStopBeforeStartAndRepeatedStopAreSafe() {
        let worker = BackgroundWorker()
        worker.stop()
        worker.stop()
    }

    func testStartExecutesBlockAndStopIsIdempotent() {
        let executed = expectation(description: "BackgroundWorker block executes")
        let worker = BackgroundWorker()
        worker.start {
            executed.fulfill()
        }
        wait(for: [executed], timeout: 2)
        worker.stop()
        worker.stop()
    }

    func testRestartRetiresTheOriginalThreadAndKeepsReplacementAlive() {
        let worker = BackgroundWorker()
        defer { worker.stop() }
        let started = expectation(description: "first thread started")
        let replaced = expectation(description: "replacement started")
        let lock = NSLock()
        var threads: [Thread] = []
        worker.start {
            lock.withLock { threads.append(Thread.current) }
            started.fulfill()
        }
        wait(for: [started], timeout: 2)
        worker.start {
            lock.withLock { threads.append(Thread.current) }
            replaced.fulfill()
        }
        wait(for: [replaced], timeout: 2)
        let captured = lock.withLock { threads }
        guard captured.count == 2 else { return XCTFail("Expected two distinct workers") }
        XCTAssertFalse(captured[0] === captured[1])
        XCTAssertFalse(captured[1].isCancelled)
        worker.stop()
        let stopped = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in captured.allSatisfy { $0.isFinished } }, object: nil
        )
        wait(for: [stopped], timeout: 3)
    }
}
