import Foundation

/// A non-recursive FIFO gate for mutating operations. Readers do not use this gate.
/// Only contended acquisitions allocate a waiter. Ownership passes directly to the oldest waiter.
final class WriterGate {
    private final class Waiter {
        let ready = DispatchSemaphore(value: 0)
        var next: Waiter?
    }

    private let guardLock = NSLock()
    private var held = false
    private var head: Waiter?
    private var tail: Waiter?
    private var waiting = 0

    func lock() {
        guardLock.lock()
        if !held {
            held = true
            guardLock.unlock()
            return
        }
        let waiter = Waiter()
        if let tail { tail.next = waiter } else { head = waiter }
        tail = waiter
        waiting += 1
        guardLock.unlock()
        waiter.ready.wait()
    }

    func unlock() {
        guardLock.lock()
        precondition(held)
        if let next = head {
            head = next.next
            if head == nil { tail = nil }
            next.next = nil
            waiting -= 1
            // Keep held set. No arriving writer can acquire ahead of the selected waiter.
            guardLock.unlock()
            next.ready.signal()
        } else {
            held = false
            guardLock.unlock()
        }
    }

    var queuedWriters: Int {
        guardLock.lock()
        defer { guardLock.unlock() }
        return waiting
    }
}
