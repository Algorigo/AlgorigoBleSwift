//
//  ViewController.swift
//  TestApp
//
//  Created by Jaehong Yoo on 2020/08/28.
//  Copyright © 2020 Algorigo. All rights reserved.
//

import UIKit
import AlgorigoBleLibrary
import RxSwift

class ViewController: UIViewController {

    static let UUID_SERVICE = "F000AA20-0451-4000-B000-000000000000"
    
    private var disposableAll: Disposable? = nil
    private var disposableDevice: Disposable? = nil
    private var disposableBag = DisposeBag()
    private var devicesAll = [BleDevice]()
    private var devicesDevice = [BleDevice]()
    
    @IBOutlet weak var allTableView: UITableView!
    @IBOutlet weak var deviceTableView: UITableView!
    
    deinit {
        disposableAll?.dispose()
        disposableDevice?.dispose()
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        // Do any additional setup after loading the view.
        
        let nibName = UINib(nibName: "DeviceTableViewCell", bundle: nil)
        self.allTableView.register(nibName, forCellReuseIdentifier: "deviceCell")
        self.deviceTableView.register(nibName, forCellReuseIdentifier: "deviceCell")
        
        BluetoothManager.instance.getConnectionStateObservable()
            .observe(on: MainScheduler.instance)
            .subscribe { [weak self] (event) in
                switch event {
                case .next(let status):
//                    print("next:\(status.bleDevice):\(status.connectionState)")
                    self?.allTableView.reloadData()
                    self?.deviceTableView.reloadData()
                default:
                    break
                }
            }
            .disposed(by: disposableBag)
    }

    @IBAction func handleScanBtn() {
        if let disposables = disposableAll {
            disposables.dispose()
        } else {
            startScan()
        }
    }
    
    @IBAction func handleScanSpecificBtn(_ sender: Any) {
        if let disposable = disposableDevice {
            disposable.dispose()
        } else {
            startScanWithServices()
        }
    }
    
    private func startScan() {
        if disposableAll == nil {
            disposableAll = BluetoothManager.instance.scanDevice()
                .subscribe(on: ConcurrentDispatchQueueScheduler(qos: .background))
                .observe(on: MainScheduler.instance)
                .do(onSubscribe: { [weak self] in
                    self?.devicesAll = []
                    self?.allTableView.reloadData()
                })
                .subscribe(onNext: { [weak self] (devices) in
//                    print("scanDevice onNextAll:\(devices.map { $0.getName() ?? $0.getIdentifier()})")
                    self?.devicesAll = devices
                    self?.allTableView.reloadData()
                }, onError: { (error) in
                    print("scanDevice onError:\(error)")
                }, onCompleted: {
                    print("scanDevice onCompleted")
                }, onDisposed: { [weak self] in
                    print("scanDevice onDisposed")
                    self?.disposableAll = nil
                })
        }
    }
    
    private func startScanWithServices() {
        if disposableDevice == nil {
//            disposableDevice = BluetoothManager.instance.scanDevice(withServices: [ViewController.UUID_SERVICE])
            disposableDevice = BluetoothManager.instance.scanAndMatchProvisioningDevices()
                .subscribe(on: ConcurrentDispatchQueueScheduler(qos: .background))
                .observe(on: MainScheduler.instance)
                .do(onSubscribe: { [weak self] in
                    self?.devicesDevice = []
                    self?.deviceTableView.reloadData()
                })
                .subscribe(onNext: { [weak self] (devices) in
//                    print("scanDevice onNext:\(devices.map { $0.getName() ?? $0.getIdentifier()})")
                    self?.devicesDevice = devices
                    self?.deviceTableView.reloadData()
                }, onError: { (error) in
                    print("scanDevice onError:\(error)")
                }, onCompleted: {
                    print("scanDevice onCompleted")
                }, onDisposed: { [weak self] in
                    print("scanDevice onDisposed")
                    self?.disposableDevice = nil
                })
        }
    }
}

extension ViewController : UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch tableView.restorationIdentifier {
        case "all":
            return devicesAll.count
        case "device":
            return devicesDevice.count
        default:
            return 0
        }
    }
    
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "deviceCell", for: indexPath) as? DeviceTableViewCell ?? DeviceTableViewCell()
        cell.delegate = self
        switch tableView.restorationIdentifier {
        case "all":
            cell.device = devicesAll[indexPath.row]
        case "device":
            cell.device = devicesDevice[indexPath.row]
        default:
            break
        }
        return cell
    }
    
    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let addAction = UIContextualAction(style: .normal, title: "추가", handler: { [weak self] (ac:UIContextualAction, view:UIView, success:(Bool) -> Void) in
            switch tableView.restorationIdentifier {
            case "all":
                if let uuidStr = self?.devicesAll[indexPath.row].getIdentifier(),
                   let uuid = UUID(uuidString: uuidStr) {
                    _ = RetrieveViewController.appendToUserDefault(uuid: uuid)
                }
            case "device":
                if let uuidStr = self?.devicesDevice[indexPath.row].getIdentifier(),
                   let uuid = UUID(uuidString: uuidStr) {
                    _ = RetrieveViewController.appendToUserDefault(uuid: uuid)
                }
            default:
                break
            }
            success(true)
        })
        return UISwipeActionsConfiguration(actions: [addAction])
    }
}

extension ViewController : DeviceTableViewCellDelegate {
    func handleCellClick(device: BleDevice) {
        _ = device.initializeProvisioning()
            .subscribe(on: ConcurrentDispatchQueueScheduler(qos: .background))
            .observe(on: MainScheduler.instance)
            .do(onCompleted: {
                print("Device connected")
            })
            .andThen(device.getProvisioningStatus())
            .do(onSuccess: { status in
                print("Device Status: \(status)")
            })
            .flatMap { _ in
                device.scanWifiList()
                    .flatMap { results in
                        print("Wi-Fi Scan Results:")
                        results.forEach { result in
                            print("- SSID: \(result.ssid)")
                        }
                        
                        return Single.just(results)
                    }
            }
            .observe(on: MainScheduler.instance)
            .flatMap { [weak self] results -> Single<(BleDevice.ProvisioningWifiInfo, String)?> in
                // 예제에 실제 Wi-Fi 자격 증명을 넣지 않고 실행할 때 입력받음
                guard let self = self else { return Single.just(nil) }
                return self.promptWifiCredentials(results: results)
            }
            .flatMapCompletable { selection in
                guard let (targetWifi, password) = selection else {
                    print("Provisioning skipped.")
                    return Completable.empty()
                }
                print("Found target SSID: \(targetWifi.ssid), starting provisioning")
                return device.cleanProvisioning()
                    .do(onCompleted: {
                        print("Cleaning completed")
                    })
                    .andThen(device.startProvisioning(provisioningWifiInfo: targetWifi, password: password))
                    .do(onCompleted: {
                        print("Provisioning completed for SSID: \(targetWifi.ssid)")
                    })
            }
        
            .subscribe(onCompleted: {
                print("All BLE Tests Completed Successfully")
            }, onError: { error in
                print("BLE Test Error: \(error.localizedDescription)")
            })
    }
    
    /// 프로비저닝할 Wi-Fi 의 SSID 와 비밀번호를 입력받음. 스캔 결과에 없는 SSID 거나 취소하면 nil
    private func promptWifiCredentials(results: [BleDevice.ProvisioningWifiInfo]) -> Single<(BleDevice.ProvisioningWifiInfo, String)?> {
        return Single.create { [weak self] single in
            let alert = UIAlertController(title: "Wi-Fi provisioning", message: "Enter the SSID and password to send to the device.", preferredStyle: .alert)
            alert.addTextField { field in
                field.placeholder = "SSID"
                field.text = results.first?.ssid
            }
            alert.addTextField { field in
                field.placeholder = "Password"
                field.isSecureTextEntry = true
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                single(.success(nil))
            })
            alert.addAction(UIAlertAction(title: "Provision", style: .default) { _ in
                let ssid = alert.textFields?[0].text ?? ""
                let password = alert.textFields?[1].text ?? ""
                if let wifi = results.first(where: { $0.ssid == ssid }) {
                    single(.success((wifi, password)))
                } else {
                    print("SSID '\(ssid)' not found in scan results. Skipping provisioning.")
                    single(.success(nil))
                }
            })
            self?.present(alert, animated: true)
            return Disposables.create()
        }
    }
    
    func handleConncectBtn(device: BleDevice) {
        switch device.connectionState {
        case .CONNECTED:
            device.disconnect()
            self.allTableView.reloadData()
        case .DISCONNECTED:
            _ = device.connect(autoConnect: false)
                .subscribe(on: ConcurrentDispatchQueueScheduler(qos: .background))
                .observe(on: MainScheduler.instance)
                .subscribe(onCompleted: {
                    print("connect onCompleted")
                }, onError: { (error) in
                    print("connect onError:\(error)")
                })
        default:
            break
        }
    }
}
