import Foundation

/// https://academy.realm.io/posts/realm-notifications-on-background-threads-with-swift/
open class BackgroundWorker: NSObject {
    private final class RunLoopState: @unchecked Sendable {
        private let lock = NSLock()
        private var runLoop: CFRunLoop?
        private var stopped = false
        private var initialBlock: (() -> Void)?

        init(initialBlock: @escaping () -> Void) {
            self.initialBlock = initialBlock
        }

        func takeInitialBlock() -> (() -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            let block = initialBlock
            initialBlock = nil
            return block
        }

        func clearInitialBlock() {
            lock.lock()
            let dropped = initialBlock
            initialBlock = nil
            lock.unlock()
            _ = dropped
        }

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        func attach(runLoop: CFRunLoop) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if stopped {
                return false
            }
            self.runLoop = runLoop
            return true
        }

        func detach() {
            lock.lock()
            runLoop = nil
            lock.unlock()
        }

        func requestStop() {
            lock.lock()
            stopped = true
            let droppedBlock = initialBlock
            initialBlock = nil
            let activeRunLoop = runLoop
            lock.unlock()
            _ = droppedBlock

            if let activeRunLoop {
                CFRunLoopPerformBlock(activeRunLoop, CFRunLoopMode.defaultMode.rawValue) {
                    CFRunLoopStop(activeRunLoop)
                }
                CFRunLoopWakeUp(activeRunLoop)
            }
        }
    }

    private let stateLock = NSLock()
    private var thread: Thread?
    private var runLoopState: RunLoopState?
    
    private let operationQueue: OperationQueue = OperationQueue()
    public var scheduler: OperationQueue { operationQueue }
    
    deinit {
        stop()
    }
    
    public func start(_ block: @escaping () -> Void) {
        operationQueue.maxConcurrentOperationCount = 1
        
        let threadName = String(describing: type(of: self))
        let state = RunLoopState(initialBlock: block)
        
        let newThread = Thread {
            defer {
                state.clearInitialBlock()
            }
            let currentRunLoop = RunLoop.current.getCFRunLoop()
            guard state.attach(runLoop: currentRunLoop) else { return }
            let keepAlivePort = Port()
            RunLoop.current.add(keepAlivePort, forMode: .default)
            defer {
                RunLoop.current.remove(keepAlivePort, forMode: .default)
                keepAlivePort.invalidate()
                state.detach()
            }

            if !state.isStopped && !Thread.current.isCancelled {
                autoreleasepool {
                    let blockToRun = state.takeInitialBlock()
                    blockToRun?()
                }
            } else {
                state.clearInitialBlock()
            }

            while !state.isStopped && !Thread.current.isCancelled {
                RunLoop.current.run(
                    mode: RunLoop.Mode.default,
                    before: Date.distantFuture
                )
            }
        }
        newThread.name = "\(threadName)-\(UUID().uuidString)"

        stateLock.lock()
        let previousThread = thread
        let previousState = runLoopState
        thread = newThread
        runLoopState = state
        stateLock.unlock()

        previousThread?.cancel()
        previousState?.requestStop()

        newThread.start()
    }
    
    public func stop() {
        stateLock.lock()
        let activeThread = thread
        let activeState = runLoopState
        thread = nil
        runLoopState = nil
        stateLock.unlock()

        activeThread?.cancel()
        activeState?.requestStop()
    }
}
