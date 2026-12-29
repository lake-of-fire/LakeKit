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

    func testStartSucceedsWhenDescriptionHasNoPunctuation() {
        final class PlainDescriptionWorker: BackgroundWorker {
            override var description: String { "PlainWorker" }
        }

        let executed = expectation(description: "PlainDescriptionWorker block executes")
        let worker = PlainDescriptionWorker()
        worker.start {
            executed.fulfill()
        }
        wait(for: [executed], timeout: 2)
        worker.stop()
    }

    func testStopAndRepeatedStartFinishActiveRunLoopThreads() {
        let firstStarted = expectation(description: "First thread started")
        let secondStarted = expectation(description: "Second thread started")
        let lock = NSLock()
        var firstThread: Thread?
        var secondThread: Thread?

        let worker = BackgroundWorker()
        worker.start {
            RunLoop.current.add(Port(), forMode: .default)
            lock.lock()
            firstThread = Thread.current
            lock.unlock()
            firstStarted.fulfill()
        }
        wait(for: [firstStarted], timeout: 2)

        worker.start {
            RunLoop.current.add(Port(), forMode: .default)
            lock.lock()
            secondThread = Thread.current
            lock.unlock()
            secondStarted.fulfill()
        }
        wait(for: [secondStarted], timeout: 2)

        let firstFinished = expectation(description: "First thread finishes after restart")
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if firstThread?.isFinished == true {
                    firstFinished.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        wait(for: [firstFinished], timeout: 3)

        worker.stop()
        let secondFinished = expectation(description: "Second thread finishes after stop")
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if secondThread?.isFinished == true {
                    secondFinished.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        wait(for: [secondFinished], timeout: 3)
    }

    func testImmediateStopAndSelfStoppingBlockFinishCleanlyWithoutRetainCycle() {
        weak var weakWorker: BackgroundWorker?
        let selfStopped = expectation(description: "Self-stopping block ran and finished")
        var workerThread: Thread?

        autoreleasepool {
            let worker = BackgroundWorker()
            weakWorker = worker

            // Rapid start/stop cycles before the worker thread necessarily attaches its run loop.
            for _ in 0..<5 {
                worker.start {}
                worker.stop()
            }

            worker.start { [weak worker] in
                workerThread = Thread.current
                worker?.stop()
                selfStopped.fulfill()
            }
            wait(for: [selfStopped], timeout: 2)
        }

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && !(workerThread?.isFinished == true && weakWorker == nil) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(workerThread?.isFinished == true)
        XCTAssertNil(weakWorker)
    }

    func testStartReleasesOneShotBlockCapturesWhileWorkerRemainsRunning() {
        final class Token {
            var executed = false
        }

        let blockExecuted = expectation(description: "BackgroundWorker block executed")
        let worker = BackgroundWorker()
        defer { worker.stop() }

        weak var weakToken: Token?
        let lock = NSLock()
        var workerThread: Thread?

        autoreleasepool {
            let token = Token()
            weakToken = token
            worker.start {
                token.executed = true
                lock.lock()
                workerThread = Thread.current
                lock.unlock()
                blockExecuted.fulfill()
            }
        }

        wait(for: [blockExecuted], timeout: 2)

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && weakToken != nil {
            Thread.sleep(forTimeInterval: 0.01)
        }

        XCTAssertNil(weakToken, "One-shot start block should not retain captures after completing")
        lock.lock()
        let isStillRunning = workerThread?.isFinished == false
        lock.unlock()
        XCTAssertTrue(isStillRunning, "Worker thread should remain running after releasing start block")
    }
}
