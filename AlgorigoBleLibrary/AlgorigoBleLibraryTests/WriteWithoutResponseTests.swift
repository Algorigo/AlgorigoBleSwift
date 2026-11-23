import XCTest
import RxSwift
@testable import AlgorigoBleLibrary

/// 응답 없는 쓰기에서 전송 버퍼가 빌 때까지 기다리는 로직
final class WriteWithoutResponseTests: XCTestCase {

    private func wait(_ completable: Completable, timeout: TimeInterval = 2) -> Result<Void, Error>? {
        let expectation = expectation(description: "completable")
        var result: Result<Void, Error>?
        _ = completable.subscribe(onCompleted: {
            result = .success(()); expectation.fulfill()
        }, onError: { error in
            result = .failure(error); expectation.fulfill()
        })
        waitForExpectations(timeout: timeout)
        return result
    }

    func testCompletesImmediatelyWhenAlreadyReady() {
        let ready = PublishSubject<Void>()
        let result = wait(BleDevice.waitUntilReadyToSend(canSend: { true }, ready: ready, timeout: 0.5))
        if case .failure(let error)? = result { XCTFail("unexpected \(error)") }
    }

    func testWaitsForReadySignal() {
        let ready = PublishSubject<Void>()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { ready.onNext(()) }
        let result = wait(BleDevice.waitUntilReadyToSend(canSend: { false }, ready: ready, timeout: 1))
        if case .failure(let error)? = result { XCTFail("unexpected \(error)") }
    }

    func testSignalBetweenCheckAndSubscribeIsNotMissed() {
        // canSend 를 확인하는 순간 신호가 이미 와 있으면(ready 를 먼저 구독했으므로) 놓치지 않음
        let ready = PublishSubject<Void>()
        let result = wait(BleDevice.waitUntilReadyToSend(canSend: { ready.onNext(()); return false }, ready: ready, timeout: 0.5))
        if case .failure(let error)? = result { XCTFail("unexpected \(error)") }
    }

    func testTimesOutWhenNeverReady() {
        let ready = PublishSubject<Void>()
        let result = wait(BleDevice.waitUntilReadyToSend(canSend: { false }, ready: ready, timeout: 0.2))
        guard case .failure(let error)? = result else { return XCTFail("expected timeout") }
        XCTAssertTrue(error is RxError, "\(error)")
    }
}
