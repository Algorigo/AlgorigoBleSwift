//
//  RequestQueue.swift
//  AlgorigoBleLibrary
//

import Foundation

/**
 * GATT 읽기/쓰기 요청을 하나씩 차례로 실행하는 큐.
 * - 진행 중인 요청이 없을 때만 다음 요청을 시작함 (확인과 시작이 lock 안에서 원자적으로 일어남)
 * - 대기 중인 요청을 취소하면 큐에서 빼서 실행하지 않음
 * - 진행 중인 요청은 시작할 때 받은 done 을 불러야(성공, 실패, 타임아웃) 다음 요청이 시작됨.
 *   구독자가 해제해도 이미 보낸 GATT 작업은 끝나야 하므로 done 전까지 다음 요청을 시작하지 않음
 */
final class RequestQueue {
    typealias RequestId = Int
    typealias Start = (_ done: @escaping () -> Void) -> Void

    private let lock = NSLock()
    private var pending: [(id: RequestId, start: Start)] = []
    private var inFlight: RequestId?
    private var nextId = 0
    // 다음 요청을 시작하는 중이면 true. 그동안 동기적으로 끝난 요청의 다음 요청은 readyToRun 에 넣어 반복문으로 시작함
    // (재귀로 시작하면 바로 실패하는 요청이 많이 쌓였을 때 스택이 깊어짐)
    private var isDraining = false
    private var readyToRun: [(id: RequestId, start: Start)] = []

    /// 요청을 넣고 id 를 돌려줌. 진행 중인 요청이 없으면 바로 시작함
    @discardableResult
    func enqueue(_ start: @escaping Start) -> RequestId {
        lock.lock()
        nextId += 1
        let id = nextId
        let startNow = inFlight == nil
        if startNow {
            inFlight = id
        } else {
            pending.append((id: id, start: start))
        }
        lock.unlock()
        if startNow {
            run(id: id, start: start)
        }
        return id
    }

    /// 대기 중인 요청이면 큐에서 빼서 실행하지 않음. 이미 시작한 요청은 그 요청의 done 이 불릴 때까지 기다림
    func cancelIfPending(_ id: RequestId) {
        lock.lock()
        pending.removeAll { $0.id == id }
        lock.unlock()
    }

    /// 대기 중인 요청 수 (테스트용)
    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    private func run(id: RequestId, start: Start) {
        let finished = AtomicFlag()
        start { [weak self] in
            // done 을 여러 번 불러도 다음 요청은 한 번만 시작함
            if finished.setOnce() {
                self?.finish(id)
            }
        }
    }

    private func finish(_ id: RequestId) {
        lock.lock()
        guard inFlight == id else {
            lock.unlock()
            return
        }
        guard !pending.isEmpty else {
            inFlight = nil
            lock.unlock()
            return
        }
        let next = pending.removeFirst()
        inFlight = next.id
        if isDraining {
            readyToRun.append(next)
            lock.unlock()
            return
        }
        isDraining = true
        lock.unlock()
        drain(first: next)
    }

    private func drain(first: (id: RequestId, start: Start)) {
        var item = first
        while true {
            run(id: item.id, start: item.start)
            lock.lock()
            if readyToRun.isEmpty {
                isDraining = false
                lock.unlock()
                return
            }
            item = readyToRun.removeFirst()
            lock.unlock()
        }
    }
}

/// 한 번만 true 로 바꿀 수 있는 플래그
final class AtomicFlag {
    private let lock = NSLock()
    private var value = false

    /// 처음 호출이면 true
    func setOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value {
            return false
        }
        value = true
        return true
    }
}
