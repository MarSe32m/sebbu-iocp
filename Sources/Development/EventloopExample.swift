#if os(Windows)
import Synchronization
import SebbuIOCP
import Foundation

import WinSDK

// NOTE: This structure should be defined in a C header to guarantee struct layout
struct Context {
    var overlapped: OVERLAPPED
    var function: EventloopFunction
}

func eventloopExample() throws {
    let eventloop = try Eventloop()
    let a = 0
    let b = 1
    try eventloop.run { _ in
        print(a, b)
    }
    Thread.sleep(forTimeInterval: 1)
    eventloop.stop()
}

typealias EventloopFunction = (_ completion: borrowing IOCompletionPort.Completion) -> Void

public final class Eventloop: Sendable {
    let iocp: IOCompletionPort
    let running: Atomic<Bool>

    public init() throws {
        self.iocp = try IOCompletionPort(numberOfConcurrentThreads: 1)
        self.running = Atomic(true)
        Thread.detachNewThread {
            self.run()
        }
    }

    func allocateContext(_ operation: @escaping EventloopFunction) -> UnsafeMutablePointer<Context> {
        let pointer = UnsafeMutablePointer<Context>.allocate(capacity: 1)
        pointer.initialize(to: Context(overlapped: OVERLAPPED(), function: operation))
        return pointer
    }

    public func run(_ operation: @escaping (_ completion: consuming IOCompletionPort.Completion) -> Void) throws {
        let pointer = UnsafeMutablePointer<EventloopFunction>.allocate(capacity: 1)
        pointer.initialize(to: operation)
        let context = allocateContext(operation)
        let overlapped = UnsafeMutableRawPointer(context).assumingMemoryBound(to: OVERLAPPED.self)
        let _ = try iocp.post(bytesTransferred: 1, key: 2, overlapped: overlapped)
    }

    public func stop() {
        running.store(false, ordering: .relaxed)
        let _ = try? iocp.post()
    }

    private func run() {
        while running.load(ordering: .relaxed) {
            do {
                var completion = try iocp.wait()
                guard let overlapped = completion.overlapped.take() else {
                    continue
                }
                let context = UnsafeMutableRawPointer(overlapped).assumingMemoryBound(to: Context.self)
                context.pointee.function(completion)
                context.deinitialize(count: 1)
                context.deallocate()
            } catch {
                print("Error in run loop:", error)
            }
        }
    }
}
#endif
