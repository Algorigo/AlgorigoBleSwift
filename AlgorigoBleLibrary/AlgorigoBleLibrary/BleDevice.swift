//
//  BleDevice.swift
//  TestBleApp
//
//  Created by Jaehong Yoo on 2020/06/12.
//  Copyright © 2020 Jaehong Yoo. All rights reserved.
//

import Foundation
import CoreBluetooth
import RxSwift
import RxRelay
import NordicWiFiProvisioner_BLE

open class BleDevice: NSObject {
    
    public struct ProvisioningStatus {
        public let version: Int
        public let state: NordicWiFiProvisioner_BLE.ConnectionState?
        public let ssid: String?
        public let bssid: String?
        public let auth: String?
        public let channel: UInt?
    }
    
    public class ProvisioningWifiInfo {
        internal let wifiInfo: WifiInfo
        
        public init(_ wifiInfo: WifiInfo) {
            self.wifiInfo = wifiInfo
        }
        
        public var ssid: String {
            return wifiInfo.ssid
        }
        
        public var bssid: String {
            return wifiInfo.bssid.description
        }
        
        public var bandId: String? {
            return wifiInfo.band?.description
        }
        
        public var channel: UInt {
            return wifiInfo.channel
        }
        
        public var auth: String? {
            return wifiInfo.auth?.description
        }
    }
    
    public enum ConnectionState : String {
        case CONNECTING = "CONNECTING"
        case DISCOVERING = "DISCONVERING"
        case CONNECTED = "CONNECTED"
        case DISCONNECTED = "DISCONNECTED"
        case DISCONNECTING = "DISCONNECTING"
    }
    
    class DisconnectedError : Error {}
    class CommunicationError : Error {}
    class DeviceManagerNotInitializedError: Error {}
    class UnsupportedProvisioningError: Error {}
    class WriteWithoutResponseNotSupportedError: Error {}
    
    class AtomicValue<T> {
        let queue = DispatchQueue(label: "queue")

        private(set) var storedValue: T

        init(_ storedValue: T) {
            self.storedValue = storedValue
        }

        var value: T {
            get {
                return queue.sync {
                    self.storedValue
                }
            }
            set { // read, write 접근 자체는 atomic하지만,
                  // 다른 쓰레드에서 데이터 변경 도중(read, write 사이)에 접근이 가능하여, 완벽한 atomic이 아닙니다.
                queue.sync {
                    self.storedValue = newValue
                }
            }
        }
        
        func acquire<S>(_ transform: (inout T) -> S) -> S {
            return queue.sync {
                return transform(&self.storedValue)
            }
        }

        // 올바른 방법
        func mutate(_ transform: (inout T) -> ()) {
            queue.sync {
                transform(&self.storedValue)
            }
        }
    }
    
    // 모든 기기의 GATT 읽기/쓰기를 하나씩 차례로 실행하는 전역 큐.
    // 예전 pushQueue 는 대기 중에 구독을 해제해도 요청이 큐에 남아 나중에 실행되었고(취소한 쓰기가 기기에 전달됨),
    // 해제할 때마다 다음 요청을 시작해 진행 중인 GATT 작업과 겹칠 수 있었음
    static let requestQueue = RequestQueue()
    /// 읽기/쓰기 응답을 기다리는 기본 시간(초). readCharacteristic(uuid:timeout:) 등으로 요청마다 바꿀 수 있음
    public static let defaultResponseTimeout: TimeInterval = 3
    // 큐가 한 기기 때문에 멈추지 않도록, 한 요청이 쓸 수 있는 최대 시간 = 응답 대기 + 이 여유(연결 대기, 특성 찾기).
    // 기본값이면 3 + 12 = 15초로 예전과 같음
    static let requestOverheadSeconds: TimeInterval = 12

    static func dispatchInterval(_ seconds: TimeInterval) -> DispatchTimeInterval {
        .milliseconds(Int((seconds * 1000).rounded()))
    }
    
    var connectionStateSubject = ReplaySubject<ConnectionState>.create(bufferSize: 1)
    public var connectionStateObservable: Observable<ConnectionState> {
        connectionStateSubject.asObserver()
    }
    public internal(set) var connectionState: ConnectionState = .DISCONNECTED {
        didSet {
            if (connectionState == .DISCONNECTED) {
                discoverSubject = PublishSubject<Any>()
                characteristicSubject = ReplaySubject<CBCharacteristic>.createUnbounded()
                notificationObservableDic.values.forEach { (tuple) in
                    tuple.subject.onError(DisconnectedError())
                }
            }
            connectionStateSubject.onNext(connectionState)
        }
    }
    public var connected: Bool {
        return connectionState == ConnectionState.CONNECTED || connectionState == ConnectionState.DISCOVERING
    }
    fileprivate var disposable: Disposable! = nil
    fileprivate var peripheral: CBPeripheral! = nil
    // 한 번의 연결에서 탐색한 characteristic 만 재생해야 하므로 연결이 끊길 때와 탐색을 시작할 때 새로 만듦
    // (재연결 후 이전 연결의 무효화된 CBCharacteristic 을 재생하면 읽기/쓰기/알림 설정이 실패하고 메모리도 계속 늘어남)
    fileprivate var characteristicSubject = ReplaySubject<CBCharacteristic>.createUnbounded()
    fileprivate var characteristicDic = AtomicValue([String: (subject: ReplaySubject<Data>, data: Data)]())
    /// peripheralIsReady(toSendWriteWithoutResponse:) 신호 (응답 없는 쓰기의 전송 버퍼가 비었음)
    fileprivate let writeWithoutResponseReadySubject = PublishSubject<Void>()
    fileprivate var notificationObservableDic: [String: (observable: Observable<Observable<Data>>, subject: ReplaySubject<Observable<Data>>)] = [:]
    fileprivate var notificationDic: [String: PublishSubject<Data>] = [:]
    // 알림 활성화(CCCD 쓰기) 결과를 기다리는 요청. didUpdateNotificationStateFor 에서 끝냄
    fileprivate var notificationStateWaiters = AtomicValue([String: PublishSubject<Void>]())
    fileprivate var discoverSubject = PublishSubject<Any>()
    // 특성 탐색이 아직 끝나지 않은 서비스. 모두 끝나야 탐색을 완료(CONNECTED)함.
    // 객체 식별자로 두어 이전 연결의 늦은 콜백은 무시함
    fileprivate var pendingServiceDiscoveries = AtomicValue(Set<ObjectIdentifier>())
    fileprivate var discoverCompletable: Completable {
        return discoverSubject.ignoreElements().asCompletable()
    }
    fileprivate(set) var deviceManager: DeviceManager?
    fileprivate var discoveredWifiList: [WifiInfo] = []
    fileprivate var connectionDelegateWrapper: ConnectionDelegateWrapper?
    fileprivate var wiFiScannerDelegateWrapper: WiFiScannerDelegateWrapper?
    fileprivate var provisionDelegateWrapper: ProvisionDelegateWrapper?
    fileprivate var infoDelegateWrapper: DeviceInfoDelegateWrapper?
    
    fileprivate var scanResult: ScanResult?

    public required init(_ peripheral: CBPeripheral) {
        self.peripheral = peripheral
        super.init()
        
        peripheral.delegate = self
    }
    
    public init(peripheral: CBPeripheral, scanResult: ScanResult) {
        self.scanResult = scanResult
        self.peripheral = peripheral
        super.init()
        
        peripheral.delegate = self
    }
    
    public func connect(autoConnect: Bool = false) -> Completable {
        var dispose = true
        return BluetoothManager.instance.connectDevice(peripheral: peripheral, autoConnect: autoConnect)
            .concat(discoverCompletable.do(onSubscribe: {
                self.discover()
            }))
            .do(onError: { (error) in
                dispose = false
                self.connectionState = .DISCONNECTED
            }, onCompleted: {
                dispose = false
                self.connectionState = .CONNECTED
            }, onSubscribe: {
                self.connectionState = .CONNECTING
            }, onSubscribed: {
            }, onDispose: {
                if dispose {
                    self.disconnect()
                }
            })
    }
    
    public func reconnect() -> Completable {
        return Single<Bool>.deferred { [weak self] in
            if let this = self {
                return Single.just(BluetoothManager.instance.getReconnectFlag(peripheral: this.peripheral))
            } else {
                return Single.error(RxError.noElements)
            }
        }.flatMapCompletable { [weak self] autoConnect in
            if let this = self {
                return this.disconnectCompletable()
                    .andThen(this.connect(autoConnect: autoConnect))
            } else {
                return Completable.error(RxError.noElements)
            }
        }
    }
    
    public func disconnect() {
        _ = disconnectCompletable()
            .subscribe(onCompleted: {
                
            }, onError: { (error) in
                debugPrint("disconnectDevice onError:\(error)")
            })
    }
    
    fileprivate func disconnectCompletable() -> Completable {
        return BluetoothManager.instance.disconnectDevice(peripheral: peripheral)
            .do(onSubscribe: {
                self.connectionState = .DISCONNECTING
            })
            .do(onCompleted: {
                self.onDisconnected()
            })
    }
    
    fileprivate func discover() {
        characteristicSubject = ReplaySubject<CBCharacteristic>.createUnbounded()
        pendingServiceDiscoveries.value = []
        connectionState = .DISCOVERING
        peripheral.discoverServices(nil)
    }
    
    func onReconnected() {
        _ = reconnectCompletable()
            .subscribe { (event) in
//                print("onReconnected \(event)")
            }
    }
    
    func reconnectCompletable() -> Completable {
        var dispose = true
        return discoverCompletable.do(onSubscribe: {
            self.discover()
        })
        .do(onError: { (error) in
            dispose = false
            self.connectionState = .DISCONNECTED
        }, onCompleted: {
            dispose = false
            self.connectionState = .CONNECTED
        }, onSubscribe: {
            self.connectionState = .CONNECTING
        }, onSubscribed: {
        }, onDispose: {
            if dispose {
                self.disconnect()
            }
        })
    }
    
    open func onDisconnected() {
        discoverSubject = PublishSubject<Any>()
        connectionState = .DISCONNECTED
    }
    
    public func getName() -> String? {
        return peripheral.name
    }
    
    public func getIdentifier() -> String {
        return peripheral.identifier.uuidString
    }
    
    public func readCharacteristic(uuid: String) -> Single<Data> {
        return readCharacteristic(uuid: uuid, timeout: BleDevice.defaultResponseTimeout)
    }

    /// - Parameter timeout: 응답(didUpdateValueFor)을 기다리는 최대 시간(초). 느린 기기에 맞춰 늘릴 수 있음
    public func readCharacteristic(uuid: String, timeout: TimeInterval) -> Single<Data> {
        return enqueueRequest { device, completion in
            device.processReadCharacteristicData(characteristicUuid: uuid, responseTimeout: timeout, completion: completion)
        }
    }
    
    public func writeCharacteristic(uuid: String, data: Data) -> Single<Data> {
        return writeCharacteristic(uuid: uuid, data: data, timeout: BleDevice.defaultResponseTimeout)
    }

    /// - Parameter timeout: 응답(didWriteValueFor)을 기다리는 최대 시간(초). 긴 쓰기나 느린 기기에 맞춰 늘릴 수 있음
    public func writeCharacteristic(uuid: String, data: Data, timeout: TimeInterval) -> Single<Data> {
        return enqueueRequest { device, completion in
            device.processWriteCharacteristicData(characteristicUuid: uuid, data: data, responseTimeout: timeout, completion: completion)
        }
    }
    
    /// 응답 없는 쓰기(.withoutResponse). 기기의 쓰기 완료 응답을 기다리지 않아 처리량이 높지만 전달을 보장하지 않음.
    /// CoreBluetooth 전송 버퍼가 차 있으면(canSendWriteWithoutResponse == false) 비워질 때까지 최대 timeout 초 기다린 뒤 씀.
    /// 특성이 writeWithoutResponse 를 지원하지 않으면 실패함. 성공하면 보낸 데이터를 돌려줌
    public func writeCharacteristicWithoutResponse(uuid: String, data: Data, timeout: TimeInterval = BleDevice.defaultResponseTimeout) -> Single<Data> {
        return enqueueRequest { device, completion in
            device.processWriteWithoutResponseData(characteristicUuid: uuid, data: data, readyTimeout: timeout, completion: completion)
        }
    }

    /// 요청을 전역 큐에 넣고, 차례가 되면 process 를 실행함. 대기 중에 구독을 해제하면 실행하지 않음
    fileprivate func enqueueRequest(_ process: @escaping (BleDevice, @escaping (Result<Data, Error>) -> Void) -> Void) -> Single<Data> {
        return Single.create { [weak self] observer in
            let id = BleDevice.requestQueue.enqueue { done in
                guard let self = self else {
                    done()
                    observer(.failure(DisconnectedError()))
                    return
                }
                process(self) { result in
                    done()
                    switch result {
                    case .success(let data):
                        observer(.success(data))
                    case .failure(let error):
                        observer(.failure(error))
                    }
                }
            }
            return Disposables.create {
                BleDevice.requestQueue.cancelIfPending(id)
            }
        }
    }
    
    public func setupNotification(uuid: String) -> Observable<Observable<Data>> {
        if notificationObservableDic[uuid] == nil {
            var isFirst = true
            let subject = ReplaySubject<Observable<Data>>.create(bufferSize: 1)
            notificationObservableDic[uuid] = (
                observable: subject.do(onSubscribe: {
                    if (isFirst) {
                        isFirst = false
                        self.processNotificationEnableData(subject: subject, characteristicUuid: uuid)
                    }
                }, onDispose: {
                    if (!subject.hasObservers) {
                        self.disableNotification(uuid: uuid)
                    }
                }), subject: subject)
        }
        return notificationObservableDic[uuid]!.observable
    }
    
    public func initializeProvisioning() -> Completable {
        guard let scanResult = self.scanResult else {
            return Completable.error(UnsupportedProvisioningError())
        }
        self.deviceManager = DeviceManager(scanResult: scanResult)
        
        return Completable.create { completable in
            self.connectionDelegateWrapper = ConnectionDelegateWrapper(
                onConnected: {
                    //                    completable(.completed)
                    // 연결 성공 시 상태값 읽기 시도
                    _ = self.getProvisioningStatus()
                        .subscribe(onSuccess: { _ in
                            completable(.completed)
                        }, onFailure: { error in
                            completable(.error(error))
                        })
                },
                onDisconnected: {
                    completable(.error(DisconnectedError()))
                },
                onFailed: { error in
                    completable(.error(error))
                },
                onStateChange: { state in }
            )
            
            self.deviceManager?.connectionDelegate = self.connectionDelegateWrapper
            self.deviceManager?.connect()
            
            return Disposables.create()
        }
    }
    
    public func scanWifiList() -> Single<[ProvisioningWifiInfo]> {
        guard let deviceManager = self.deviceManager else {
            return Single.error(DeviceManagerNotInitializedError())
        }
        
        let discoveredSsids = AtomicValue(Set<String>())
        
        return Observable<ProvisioningWifiInfo>.create { observer in
            self.wiFiScannerDelegateWrapper = WiFiScannerDelegateWrapper(
                onDiscovered: { wifi, _ in
                    guard !wifi.ssid.isEmpty else { return }
                    
                    let inserted = discoveredSsids.acquire { set -> Bool in
                        return set.insert(wifi.ssid).inserted
                    }
                    
                    if inserted {
                        let result = ProvisioningWifiInfo(wifi)
                        observer.onNext(result)
                    }
                },
                onStart: {},
                onStop: {
                    observer.onCompleted()
                }
            )
            
            do {
                deviceManager.wifiScannerDelegate = self.wiFiScannerDelegateWrapper
                try deviceManager.startScan()
            } catch {
                observer.onError(error)
            }
            
            return Disposables.create {
                do {
                    try deviceManager.stopScan()
                } catch {
                    debugPrint("Failed to stop scan: \(error)")
                }
            }
        }
        .scan(into: [ProvisioningWifiInfo]()) { acc, wifi in
            if acc.first(where: { $0.ssid == wifi.ssid }) == nil {
                acc.append(wifi)
            }
        }
        .filter { !$0.isEmpty }
        .debounce(.milliseconds(500), scheduler: MainScheduler.instance)
        .take(1)
        .asSingle()
        .do(onDispose: { [weak self] in
            guard let self = self, let deviceManager = self.deviceManager else { return }
            do {
                try deviceManager.stopScan()
                debugPrint("Scan stopped successfully")
            } catch {
                debugPrint("Failed to stop scan: \(error)")
            }
        })
    }
    
    public func startProvisioning(provisioningWifiInfo: ProvisioningWifiInfo, password: String) -> Completable {
        guard let deviceManager = self.deviceManager else {
            return Completable.error(DeviceManagerNotInitializedError())
        }
        
        return Completable.create { completable in
            self.provisionDelegateWrapper = ProvisionDelegateWrapper(
                onProvisionResult: { _ in },
                onForgetResult: { _ in },
                onStateChange: { state in
                    switch state {
                    case .connected:
                        completable(.completed)
                    case .connectionFailed(let error):
                        completable(.error(error))
                    case .disconnected:
                        _ = self.getProvisioningStatus()
                            .retry(when: { (errors: Observable<Error>) in
                                errors.enumerated().flatMap { attempt, error -> Observable<Int> in
                                    if attempt >= 9 {
                                        return Observable.error(error)
                                    }
                                    return Observable<Int>.just(attempt).delay(.seconds(1), scheduler: MainScheduler.instance)
                                }
                            })
                            .subscribe(onSuccess: { provisioningStatus in
                                guard
                                    let state = provisioningStatus.state,
                                    let ssid = provisioningStatus.ssid
                                else {
                                    completable(.error(DisconnectedError()))
                                    return
                                }
                                
                                if state == .connected && ssid == provisioningWifiInfo.wifiInfo.ssid {
                                    completable(.completed)
                                } else {
                                    completable(.error(DisconnectedError()))
                                }
                            }, onFailure: { error in
                                completable(.error(error))
                            })
                    default:
                        break
                    }
                }
            )
            
            deviceManager.provisionerDelegate = self.provisionDelegateWrapper
            
            do {
                try deviceManager.setConfig(wifi: provisioningWifiInfo.wifiInfo, passphrase: password, volatileMemory: false)
            } catch {
                completable(.error(error))
            }
            
            return Disposables.create()
        }
    }
    
    public func cleanProvisioning() -> Completable {
        guard let deviceManager = self.deviceManager else {
            return Completable.error(DeviceManagerNotInitializedError())
        }
        
        return Completable.create { completable in
            self.provisionDelegateWrapper = ProvisionDelegateWrapper(
                onProvisionResult: { _ in },
                onForgetResult: { result in
                    switch result {
                    case .success:
                        completable(.completed)
                    case .failure(let error):
                        completable(.error(error))
                    }
                },
                onStateChange: { _ in }
            )
            
            deviceManager.provisionerDelegate = self.provisionDelegateWrapper
            
            do {
                try deviceManager.forgetConfig()
            } catch {
                completable(.error(error))
            }
            
            return Disposables.create()
        }
    }
    
    public func getProvisioningStatus() -> Single<ProvisioningStatus> {
        guard let deviceManager = self.deviceManager else {
            return Single.error(DeviceManagerNotInitializedError())
        }
        
        return Single.create { single in
            var versionValue: Int?
            var statusValue: DeviceStatus?
            
            func tryEmit() {
                guard let version = versionValue, let status = statusValue else { return }
                
                let state = status.state
                let ssid = status.provisioningInfo?.ssid
                let bssid = status.provisioningInfo?.bssid.description
                let auth = status.provisioningInfo?.auth?.description
                let channel = status.provisioningInfo?.channel
                
                let result = ProvisioningStatus(
                    version: version,
                    state: state,
                    ssid: ssid,
                    bssid: bssid,
                    auth: auth,
                    channel: channel
                )
                
                single(.success(result))
            }
            
            self.infoDelegateWrapper = DeviceInfoDelegateWrapper(
                onVersionReceived: { result in
                    if case .success(let value) = result {
                        versionValue = value
                        tryEmit()
                    } else if case .failure(let error) = result {
                        single(.failure(error))
                    }
                },
                onDeviceStatusReceived: { result in
                    if case .success(let value) = result {
                        statusValue = value
                        tryEmit()
                    } else if case .failure(let error) = result {
                        single(.failure(error))
                    }
                }
            )
            
            deviceManager.infoDelegate = self.infoDelegateWrapper
            
            do {
                try deviceManager.readVersion()
                try deviceManager.readDeviceStatus()
            } catch {
                single(.failure(error))
            }
            
            return Disposables.create()
        }
    }
    
    fileprivate func disableNotification(uuid: String) {
        notificationObservableDic.removeValue(forKey: uuid)
        notificationDic.removeValue(forKey: uuid)
        processNotificationDisableData(characteristicUuid: uuid)
    }
    
    fileprivate func processReadCharacteristicData(characteristicUuid: String, responseTimeout: TimeInterval, completion: @escaping (Result<Data, Error>) -> Void) {
        _ = getConnectedCompletable()
            .andThen(getCharacteristic(uuid: characteristicUuid))
            .flatMap { (characteristic) -> Single<Data> in
                let dataSubject = ReplaySubject<Data>.create(bufferSize: 1)
                self.characteristicDic.mutate({ dict in
                    dict[characteristicUuid] = (subject: dataSubject, data: Data())
                })
                return Completable.create { (observer) -> Disposable in
                    self.readCharacteristicInner(characteristic: characteristic)
                    observer(.completed)
                    return Disposables.create()
                }
                .andThen(dataSubject.firstOrError())
                .timeout(BleDevice.dispatchInterval(responseTimeout), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
                .do(onError: { (error) in
                    self.characteristicDic.mutate({ dict in
                        dict.removeValue(forKey: characteristicUuid)
                    })
                })
            }
            .timeout(BleDevice.dispatchInterval(responseTimeout + BleDevice.requestOverheadSeconds), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
            .subscribe(onSuccess: { (data) in
                completion(.success(data))
            }, onFailure: { (error) in
                completion(.failure(error))
            })
    }
    
    fileprivate func processWriteCharacteristicData(characteristicUuid: String, data: Data, responseTimeout: TimeInterval, completion: @escaping (Result<Data, Error>) -> Void) {
        _ = getConnectedCompletable()
            .andThen(getCharacteristic(uuid: characteristicUuid))
            .flatMap { (characteristic) -> Single<Data> in
                let dataSubject = ReplaySubject<Data>.create(bufferSize: 1)
                self.characteristicDic.mutate { dict in
                    dict[characteristicUuid] = (subject: dataSubject, data: data)
                }
                return Completable.create { (observer) -> Disposable in
                    self.writeCharacteristicInner(characteristic: characteristic, data: data)
                    observer(.completed)
                    return Disposables.create()
                }
                .andThen(dataSubject.firstOrError())
                .timeout(BleDevice.dispatchInterval(responseTimeout), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
                .do(onError: { (error) in
                    self.characteristicDic.mutate { dict in
                        dict.removeValue(forKey: characteristicUuid)
                    }
                })
            }
            .timeout(BleDevice.dispatchInterval(responseTimeout + BleDevice.requestOverheadSeconds), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
            .subscribe(onSuccess: { (data) in
                completion(.success(data))
            }, onFailure: { (error) in
                completion(.failure(error))
            })
    }
    
    fileprivate func processWriteWithoutResponseData(characteristicUuid: String, data: Data, readyTimeout: TimeInterval, completion: @escaping (Result<Data, Error>) -> Void) {
        _ = getConnectedCompletable()
            .andThen(getCharacteristic(uuid: characteristicUuid))
            .flatMap { (characteristic) -> Single<Data> in
                guard characteristic.properties.contains(.writeWithoutResponse) else {
                    return Single.error(WriteWithoutResponseNotSupportedError())
                }
                return BleDevice.waitUntilReadyToSend(
                    canSend: { [weak self] in self?.peripheral.canSendWriteWithoutResponse ?? true },
                    ready: self.writeWithoutResponseReadySubject.asObservable(),
                    timeout: readyTimeout
                )
                .andThen(Single.deferred {
                    self.peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
                    return Single.just(data)
                })
            }
            .timeout(BleDevice.dispatchInterval(readyTimeout + BleDevice.requestOverheadSeconds), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
            .subscribe(onSuccess: { (data) in
                completion(.success(data))
            }, onFailure: { (error) in
                completion(.failure(error))
            })
    }

    /// 지금 보낼 수 있으면 바로, 아니면 ready 신호가 올 때까지(최대 timeout 초) 기다림.
    /// ready 를 먼저 구독한 뒤 canSend 를 확인해, 확인과 구독 사이에 온 신호를 놓치지 않음
    static func waitUntilReadyToSend(canSend: @escaping () -> Bool, ready: Observable<Void>, timeout: TimeInterval, scheduler: SchedulerType = ConcurrentDispatchQueueScheduler(qos: .background)) -> Completable {
        return Observable.merge(
            ready,
            Observable<Void>.deferred { canSend() ? .just(()) : .empty() }
        )
        .take(1)
        .ignoreElements()
        .asCompletable()
        .timeout(dispatchInterval(timeout), scheduler: scheduler)
    }

    /// 알림을 켜고 didUpdateNotificationStateFor 로 결과를 받은 뒤에 스트림을 내보냄.
    /// 예전에는 setNotifyValue 직후 바로 내보내 CCCD 쓰기 실패를 알 수 없었음. 실패하거나 3초 안에 결과가 없으면 오류로 끝냄
    fileprivate func processNotificationEnableData(subject: ReplaySubject<Observable<Data>>, characteristicUuid: String) {
        _ = getConnectedCompletable()
            .andThen(getCharacteristic(uuid: characteristicUuid))
            .flatMapCompletable({ (characteristic) -> Completable in
                let waiter = PublishSubject<Void>()
                self.notificationStateWaiters.mutate { $0[characteristicUuid] = waiter }
                return waiter
                    .take(1)
                    .ignoreElements()
                    .asCompletable()
                    .do(onSubscribed: {
                        self.setCharacteristicNotificationInner(characteristic: characteristic, data: true)
                    })
                    .timeout(DispatchTimeInterval.seconds(3), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
                    .do(onDispose: {
                        self.notificationStateWaiters.mutate { waiters in
                            if waiters[characteristicUuid] === waiter {
                                waiters.removeValue(forKey: characteristicUuid)
                            }
                        }
                    })
            })
            .subscribe(onCompleted: {
                let dataSubject = PublishSubject<Data>()
                self.notificationDic[characteristicUuid] = dataSubject
                subject.on(.next(dataSubject))
            }, onError: { (error) in
                subject.on(.error(error))
            })
    }
    
    fileprivate func processNotificationDisableData(characteristicUuid: String) {
        _ = getCharacteristic(uuid: characteristicUuid)
            .flatMapCompletable({ (characteristic) -> Completable in
                return Completable.create { (observer) -> Disposable in
                    self.setCharacteristicNotificationInner(characteristic: characteristic, data: false)
                    observer(.completed)
                    return Disposables.create()
                }
            })
            .subscribe(onCompleted: {
            }, onError: { (error) in
                debugPrint("getCharacteristic onError \(error)")
            })
    }
    
    fileprivate func getConnectedCompletable() -> Completable {
        return connectionStateSubject
            .filter { (connectionState) -> Bool in
                connectionState != .CONNECTING && connectionState != .DISCOVERING
            }
            .do(onNext: { (connectionState) in
                if (connectionState != .CONNECTED) {
                    throw DisconnectedError()
                }
            })
            .firstOrError()
            .asCompletable()
    }
    
    fileprivate func getCharacteristic(uuid: String) -> Single<CBCharacteristic> {
        return characteristicSubject
            .filter({ (characteristic) -> Bool in
                characteristic.uuid.uuidString == uuid
            })
            .take(for: DispatchTimeInterval.seconds(1), scheduler: ConcurrentDispatchQueueScheduler(qos: .background))
            .firstOrError()
    }
    
    fileprivate func readCharacteristicInner(characteristic: CBCharacteristic) {
        peripheral.readValue(for: characteristic)
    }
    
    fileprivate func writeCharacteristicInner(characteristic: CBCharacteristic, data: Data) {
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
    }
    
    fileprivate func setCharacteristicNotificationInner(characteristic: CBCharacteristic, data: Bool) {
        peripheral.setNotifyValue(data, for: characteristic)
    }
}

extension BleDevice: CBPeripheralDelegate {
    /// 이 특성에 대기 중인 읽기/쓰기 요청이 있으면 맵에서 꺼냄 (확인과 제거를 한 번에)
    fileprivate func takePendingRequest(for characteristic: CBCharacteristic) -> (subject: ReplaySubject<Data>, data: Data)? {
        characteristicDic.acquire { dict in
            dict.removeValue(forKey: characteristic.uuid.uuidString)
        }
    }

    //CBPeripheralDelegate Override Methods
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            debugPrint("error : peripheral didDiscoverServices: \(peripheral.name ?? peripheral.identifier.uuidString), error: \(error.localizedDescription)")
            // 예전처럼 탐색 오류여도 연결은 진행함 (명령은 특성을 찾지 못해 실패함)
            discoverSubject.onCompleted()
            return
        }
        self.peripheral = peripheral
        // 탐색 결과가 nil 이어도 크래시하지 않도록 강제 언래핑하지 않음
        let services = peripheral.services ?? []
        if services.isEmpty {
            discoverSubject.onCompleted()
            return
        }
        // 예전에는 여기서 바로 탐색을 완료해, 특성 탐색이 끝나기 전에 CONNECTED 가 되어 첫 명령이
        // getCharacteristic 의 1초 대기 안에 특성을 찾지 못하고 noElements 로 실패할 수 있었음.
        // 모든 서비스의 특성 탐색이 끝난 뒤 완료함
        pendingServiceDiscoveries.value = Set(services.map { ObjectIdentifier($0) })
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            // 탐색이 오류로 끝나면 service.characteristics 가 nil 이므로 강제 언래핑하면 크래시함
            debugPrint("error : peripheral didDiscoverCharacteristicsFor: \(service.uuid.uuidString), error: \(error.localizedDescription)")
        } else {
            for characteristic in service.characteristics ?? [] {
                characteristicSubject.on(.next(characteristic))
            }
        }
        // 오류로 끝난 서비스도 끝난 것으로 셈. 마지막 서비스가 끝나면 탐색 완료
        let allDone = pendingServiceDiscoveries.acquire { pending -> Bool in
            guard pending.remove(ObjectIdentifier(service)) != nil else {
                return false
            }
            return pending.isEmpty
        }
        if allDone {
            discoverSubject.onCompleted()
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        // 대기 중인 읽기를 확인하고 꺼내는 일을 한 번에 함 (예전에는 읽기와 제거가 나뉘어 그 사이에 다른 스레드가 끼어들 수 있었음)
        if let subjectAndData = takePendingRequest(for: characteristic) {
            // 읽기가 실패하면 이전 값을 성공으로 돌려주지 않고 오류를 전달
            if let error = error {
                subjectAndData.subject.on(.error(error))
            } else {
                subjectAndData.subject.on(.next(characteristic.value ?? subjectAndData.data))
            }
        } else if let subject = notificationDic[characteristic.uuid.uuidString], let _value = characteristic.value {
            if let error = error {
                debugPrint("error : peripheral didUpdateValueFor notification: \(characteristic.uuid.uuidString), error: \(error.localizedDescription)")
            } else {
                subject.on(.next(_value))
            }
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let subjectAndData = takePendingRequest(for: characteristic) {
            // 쓰기가 실패하면 보낸 데이터를 성공으로 돌려주지 않고 오류를 전달
            if let error = error {
                subjectAndData.subject.on(.error(error))
            } else {
                subjectAndData.subject.on(.next(characteristic.value ?? subjectAndData.data))
            }
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = characteristic.uuid.uuidString
        let waiter = notificationStateWaiters.acquire { waiters in
            waiters.removeValue(forKey: uuid)
        }
        if let error = error {
            debugPrint("error : peripheral didUpdateNotificationStateFor: \(uuid), error: \(error.localizedDescription)")
            waiter?.onError(error)
        } else {
            waiter?.onNext(())
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        writeWithoutResponseReadySubject.onNext(())
    }
}
