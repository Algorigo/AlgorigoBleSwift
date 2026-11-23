//
//  InitializableBleDevice.swift
//  AlgorigoBleLibrary
//
//  Created by rouddy on 2020/09/24.
//  Copyright © 2020 Jaehong Yoo. All rights reserved.
//

import Foundation
import RxSwift
import RxRelay
import CoreBluetooth
import NordicWiFiProvisioner_BLE

open class InitializableBleDevice: BleDevice {
    
    private var initialized = false
    private let initialzeRelay = PublishRelay<ConnectionState>()
    
    required public init(_ peripheral: CBPeripheral) {
        super.init(peripheral)
    }
    
    /// Nordic Wi-Fi 프로비저닝 기기용. scanResult 가 있어야 initializeProvisioning() 등 프로비저닝 API 를 쓸 수 있음
    /// (지정 이니셜라이저를 따로 정의하지 않은 서브클래스는 이 이니셜라이저를 그대로 상속함)
    public override init(peripheral: CBPeripheral, scanResult: ScanResult) {
        super.init(peripheral: peripheral, scanResult: scanResult)
    }
    
    public override var connectionStateObservable: Observable<BleDevice.ConnectionState> {
        return super.connectionStateObservable
            .filter { [weak self] (connectionState) -> Bool in
                connectionState != .CONNECTED || (self?.initialized ?? false)
            }
    }
    public override var connectionState: BleDevice.ConnectionState {
        get {
            if super.connectionState == .CONNECTED && !initialized {
                return .DISCOVERING
            } else {
                return super.connectionState
            }
        }
        set {
            super.connectionState = newValue
        }
    }
    
    public override var connected: Bool {
        get {
            super.connected && initialized
        }
    }
    
    public override func connect(autoConnect: Bool = false) -> Completable {
        super.connect(autoConnect: autoConnect)
            .delay(RxTimeInterval.milliseconds(100), scheduler: ConcurrentDispatchQueueScheduler.init(qos: .background))
            .concat(getInitialize())
    }
    
    private func getInitialize() -> Completable {
        Completable.deferred { [weak self] () -> PrimitiveSequence<CompletableTrait, Never> in
            self?.initialzeCompletable() ?? Completable.never()
        }
        .do(onCompleted: { [weak self] in
            self?.initialized = true
            self?.connectionState = .CONNECTED
        })
    }
    
    //Abstract
    open func initialzeCompletable() -> Completable {
        fatalError("Subsclasses need to implement the 'scannedIdentifier' method.")
    }
    
    override func reconnectCompletable() -> Completable {
        super.reconnectCompletable()
            .delay(RxTimeInterval.milliseconds(100), scheduler: ConcurrentDispatchQueueScheduler.init(qos: .background))
            .andThen(getInitialize())
    }
    
    open override func onDisconnected() {
        super.onDisconnected()
        initialized = false
    }
}
