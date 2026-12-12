import CoreFoundation
import Foundation

/// https://academy.realm.io/posts/realm-notifications-on-background-threads-with-swift/
open class BackgroundWorker: NSObject {
    private let lock = NSLock()
    private var activeRun: Run?

    /// A thread only observes its own cancellation and can never consume a
    /// replacement's setup closure. The lock also covers cancellation before start.
    private final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var setup: (() -> Void)?
        private var thread: Thread?
        private var runLoop: CFRunLoop?

        init(_ setup: @escaping () -> Void) { self.setup = setup }

        func execute() {
            let current = Thread.current
            let port = Port()
            RunLoop.current.add(port, forMode: .default)
            defer { port.invalidate() }
            defer {
                lock.withLock {
                    thread = nil
                    runLoop = nil
                }
            }
            guard begin(on: current) else { return }
            while !current.isCancelled {
                _ = RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }

        private func begin(on current: Thread) -> Bool {
            let block = lock.withLock {
                defer { setup = nil }
                thread = current
                runLoop = CFRunLoopGetCurrent()
                return setup
            }
            guard let block else { return false }
            block()
            return true
        }

        func cancel() {
            lock.withLock {
                setup = nil
                thread?.cancel()
                if let runLoop {
                    // Cover cancellation between the loop condition and run().
                    CFRunLoopPerformBlock(runLoop, RunLoop.Mode.default.rawValue as CFString) {
                        CFRunLoopStop(CFRunLoopGetCurrent())
                    }
                    CFRunLoopWakeUp(runLoop)
                }
            }
        }
    }

    private let operationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    public var scheduler: OperationQueue { operationQueue }

    deinit { stop() }

    public func start(_ block: @escaping () -> Void) {
        let run = Run(block)
        let worker = Thread { run.execute() }
        worker.name = "\(String(describing: type(of: self)))-\(UUID().uuidString)"
        replaceActiveRun(with: run)
        worker.start()
    }

    public func stop() {
        replaceActiveRun(with: nil)
    }

    private func replaceActiveRun(with replacement: Run?) {
        let previous = lock.withLock {
            defer { activeRun = replacement }
            return activeRun
        }
        previous?.cancel()
    }
}
