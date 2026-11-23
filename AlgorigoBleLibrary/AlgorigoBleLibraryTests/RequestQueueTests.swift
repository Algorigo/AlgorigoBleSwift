import XCTest
@testable import AlgorigoBleLibrary

final class RequestQueueTests: XCTestCase {

    func testRequestsRunOneAtATimeInOrder() {
        let queue = RequestQueue()
        var log = [String]()
        var dones = [String: () -> Void]()

        for name in ["A", "B", "C"] {
            queue.enqueue { done in
                log.append("start \(name)")
                dones[name] = done
            }
        }

        XCTAssertEqual(log, ["start A"])
        dones["A"]!()
        XCTAssertEqual(log, ["start A", "start B"])
        dones["B"]!()
        XCTAssertEqual(log, ["start A", "start B", "start C"])
    }

    func testCancelledPendingRequestIsNeverRun() {
        let queue = RequestQueue()
        var log = [String]()
        var doneA: (() -> Void)?

        queue.enqueue { done in
            log.append("A")
            doneA = done
        }
        let cancelled = queue.enqueue { done in
            log.append("cancelled write")
            done()
        }
        queue.enqueue { done in
            log.append("C")
            done()
        }

        queue.cancelIfPending(cancelled)
        XCTAssertEqual(queue.pendingCount, 1)
        doneA!()

        XCTAssertEqual(log, ["A", "C"])
    }

    func testCancellingInFlightRequestDoesNotStartNextUntilDone() {
        let queue = RequestQueue()
        var log = [String]()
        var doneA: (() -> Void)?

        let inFlight = queue.enqueue { done in
            log.append("A")
            doneA = done
        }
        queue.enqueue { done in
            log.append("B")
            done()
        }

        // 진행 중인 GATT 작업은 끝나야 하므로 취소해도 다음 요청을 시작하지 않음 (예전에는 해제할 때마다 다음 요청을 시작해 겹쳤음)
        queue.cancelIfPending(inFlight)
        XCTAssertEqual(log, ["A"])

        doneA!()
        XCTAssertEqual(log, ["A", "B"])
    }

    func testDoneCalledTwiceStartsNextOnlyOnce() {
        let queue = RequestQueue()
        var started = 0
        var doneA: (() -> Void)?

        queue.enqueue { done in doneA = done }
        queue.enqueue { _ in started += 1 }
        queue.enqueue { _ in started += 1 }

        doneA!()
        doneA!()

        XCTAssertEqual(started, 1)
    }

    func testConcurrentEnqueueNeverRunsTwoAtOnce() {
        let queue = RequestQueue()
        let lock = NSLock()
        var running = 0
        var maxRunning = 0
        var completed = 0
        let finished = expectation(description: "all requests done")
        let total = 200

        DispatchQueue.concurrentPerform(iterations: total) { _ in
            queue.enqueue { done in
                lock.lock()
                running += 1
                maxRunning = max(maxRunning, running)
                lock.unlock()
                DispatchQueue.global().async {
                    lock.lock()
                    running -= 1
                    completed += 1
                    let all = completed == total
                    lock.unlock()
                    done()
                    if all { finished.fulfill() }
                }
            }
        }

        wait(for: [finished], timeout: 10)
        XCTAssertEqual(maxRunning, 1)
    }
}

final class RequestQueueSynchronousCompletionTests: XCTestCase {

    func testManySynchronouslyFailingRequestsDoNotRecurse() {
        let queue = RequestQueue()
        var doneFirst: (() -> Void)?
        var ran = 0

        queue.enqueue { done in doneFirst = done }
        for _ in 0..<10_000 {
            // 연결이 끊겨 바로 실패하는 요청처럼 start 안에서 done 을 바로 부름
            queue.enqueue { done in
                ran += 1
                done()
            }
        }

        doneFirst!()

        XCTAssertEqual(ran, 10_000)
        XCTAssertEqual(queue.pendingCount, 0)
        // 큐가 비었으므로 새 요청은 바로 시작됨
        var startedImmediately = false
        queue.enqueue { _ in startedImmediately = true }
        XCTAssertTrue(startedImmediately)
    }
}
