import XCTest
@testable import AlgorigoBleLibrary

/// 응답 콜백이 대기 중인 요청을 꺼낼 때 쓰는 "확인하고 제거" 가 한 번에 일어나는지
final class AtomicValueTests: XCTestCase {

    func testConcurrentTakeRemovesEntryExactlyOnce() {
        for _ in 0..<500 {
            let dict = BleDevice.AtomicValue([String: Int]())
            dict.mutate { $0["uuid"] = 1 }
            let takers = 8
            let lock = NSLock()
            var taken = 0
            DispatchQueue.concurrentPerform(iterations: takers) { _ in
                let value = dict.acquire { $0.removeValue(forKey: "uuid") }
                if value != nil {
                    lock.lock(); taken += 1; lock.unlock()
                }
            }
            XCTAssertEqual(taken, 1)
            XCTAssertNil(dict.value["uuid"])
        }
    }
}

final class ResponseTimeoutTests: XCTestCase {

    func testDefaultTimeoutKeepsTheOldLimits() {
        // 기본값이면 응답 3초, 요청 전체 15초로 예전과 같음
        XCTAssertEqual(BleDevice.dispatchInterval(BleDevice.defaultResponseTimeout), .milliseconds(3000))
        XCTAssertEqual(BleDevice.dispatchInterval(BleDevice.defaultResponseTimeout + BleDevice.requestOverheadSeconds), .milliseconds(15000))
    }

    func testFractionalSecondsAreConverted() {
        XCTAssertEqual(BleDevice.dispatchInterval(0.5), .milliseconds(500))
        XCTAssertEqual(BleDevice.dispatchInterval(10), .milliseconds(10000))
    }
}
