# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

The Swift package product and module are named **`AlgorigoBleLibrary`**. The library wraps CoreBluetooth using RxSwift and RxRelay and provisions Wi-Fi over BLE with Nordic's `NordicWiFiProvisioner-BLE` product.

The distribution manifest is `Package.swift`. It declares iOS 13 and macOS 10.13.

Consumers resolve git tags. `SmartChairBle_iOS` depends on `0.2.7+` via SPM, and `AlgoHealth_iOS` gets it transitively through `AlgorigoPlatformSwift`.

## Layout and commands

`AlgorigoBleLibrary.xcworkspace` groups three things:
- `Package.swift`.
- `AlgorigoBleLibrary/AlgorigoBleLibrary.xcodeproj`: a framework target plus the `AlgorigoBleLibraryTests` bundle. Its RxSwift and Nordic dependencies are SPM references inside the project.
- `App/App.xcodeproj`: a UIKit sample app that embeds `AlgorigoBleLibrary.framework` from the workspace's build products.

```bash
xcodebuild -list -workspace AlgorigoBleLibrary.xcworkspace     # schemes are auto-created, not committed
xcodebuild -workspace AlgorigoBleLibrary.xcworkspace -scheme AlgorigoBleLibrary \
  -destination 'generic/platform=iOS' IPHONEOS_DEPLOYMENT_TARGET=15.0 build
xcodebuild -workspace AlgorigoBleLibrary.xcworkspace -scheme App \
  -destination 'generic/platform=iOS Simulator' build
xcodebuild test -workspace AlgorigoBleLibrary.xcworkspace -scheme AlgorigoBleLibrary \
  -destination 'platform=iOS Simulator,name=<device>' \
  -only-testing:AlgorigoBleLibraryTests/AlgorigoBleLibraryTests/testExample
```

Tests are Xcode templates only. Real verification needs a physical device with BLE peripherals.

**Adding a source file.** SwiftPM includes Swift files under the target path in `Package.swift`. The framework Xcode project uses explicit file references, so add the file to its target too. Keep its package requirements aligned with `Package.swift`.

## Architecture

**`BluetoothManager.instance`** is a singleton `CBCentralManagerDelegate` that owns the one `CBCentralManager`.
- **Device factory.** Set `bleDeviceDelegate` (or call `initialize(bleDeviceDelegate:)`) to a `BleDeviceDelegate`. It maps each `CBPeripheral` to your `BleDevice` subclass, or returns `nil` to ignore it. Created devices are cached per peripheral in `deviceDic` and are never recreated.
- **Bluetooth state.** Scan, retrieve, and connect first go through `checkBluetoothStatus()`. It waits for the first state update, then errors unless the latest state is `.poweredOn`.
- **`scanDevice(withServices:)`** emits the cumulative device list only when the list grows. The `intervalSec:` overload stops after N seconds.
- **Concurrent scans stack.** Discoveries go only to the most recently started scan (`scanSubjects.last`), and its service filter is the active one. When that scan ends, the previous scan's filter is restored.
- **`scanAndMatchProvisioningDevices()`** runs a CoreBluetooth scan and a Nordic `Scanner` together. It joins them by peripheral UUID and builds devices via `createBleDeviceWithProvisioing(peripheral:scanResult:)`.
- **`retrieveDevice(identifiers:)`** reconnects to known peripherals without scanning.
- **`getConnectionStateObservable()`** merges the connection state of every managed device.

**`BleDevice`** (open class) is one peripheral, and it is the `CBPeripheralDelegate`.
- `connect(autoConnect:)` connects and then runs a full service and characteristic discovery. Disposing the subscription before it completes disconnects. With `autoConnect: true`, the manager reconnects after an unexpected disconnect and re-runs discovery (`onReconnected`).
- `readCharacteristic` / `writeCharacteristic` return `Single<Data>`. **All reads and writes across all devices go through one static FIFO (`pushQueue`), with one operation in flight globally.**
  - Each operation has a 1 s characteristic-lookup window and a 3 s response timeout.
  - Writes are always `.withResponse`.
- `setupNotification(uuid:)` returns `Observable<Observable<Data>>`. The outer stream emits once notifications are enabled, and the inner stream carries the values. Notifications are disabled when the last subscriber disposes.
- Wi-Fi provisioning goes through the Nordic `DeviceManager`: `initializeProvisioning`, `scanWifiList`, `startProvisioning(provisioningWifiInfo:password:)`, `cleanProvisioning`, `getProvisioningStatus`.
  - These need a device built with `init(peripheral:scanResult:)`. Otherwise they fail with `UnsupportedProvisioningError`.
  - `ProvisioningDelegateWrappers.swift` adapts the Nordic delegate protocols to closures.

**`InitializableBleDevice`** is the base class for real device drivers. Override `initialzeCompletable()` (note the spelling) to run a post-connect handshake. It runs after `connect`/reconnect plus a 100 ms delay.
- Until the handshake completes, `connectionState` reports `.DISCOVERING` and `connected` is `false`. `.CONNECTED` is filtered out of `connectionStateObservable`.
- It has `required init(_ peripheral:)` and `init(peripheral:scanResult:)`. A subclass that defines no designated initializers inherits both, so it can be built with a Nordic `ScanResult` and use the provisioning API (this is how SmartChairBle's `SC50Device` needs to be created).

## Gotchas

- Characteristic matching compares against `CBUUID.uuidString`. Pass 128-bit UUIDs in uppercase and 16-bit UUIDs in short form (for example `"2A19"`).
- If a read is pending on a characteristic that also notifies, the next value goes to the read, not to the notification stream (`peripheral(_:didUpdateValueFor:error:)`).
- A read or write whose delegate callback carries an `error` fails its `Single` with that error. It never reports the old or sent value as success. A notification update with an error emits nothing.
- `characteristicSubject` replays only the current connection's characteristics. It is recreated when the state becomes `.DISCONNECTED` and when discovery starts, because a stale `CBCharacteristic` from an earlier connection fails reads and writes ("API MISUSE").
- Discovery callbacks never force-unwrap `peripheral.services` / `service.characteristics`; a discovery error is logged and skipped.
- `ConnectionState.DISCOVERING` has the raw value `"DISCONVERING"` (sic). Don't persist or compare raw values.
- The sample app `App/App/ViewController.swift` hardcodes a test Wi-Fi SSID and password for provisioning. Don't copy it, and don't add more credentials.
- `.gitignore` lists `*.xcworkspacedata` and `Package.resolved`, but the workspace's copies are already tracked, so edits to them still show up in diffs.

## Releasing

Git-flow: `master`, `develop`, `release/X.Y.Z`, `feature/*`. A release commit `version name X.Y.Z` updates two places:
- `AlgorigoBleLibrary.version` in `AlgorigoBleLibrary/AlgorigoBleLibrary/AlgorigoBleLibrary.swift`.
- The `version name :` line in `README.md`.

Use the bare release version as the Git tag (for example, `0.2.7`). Commit messages are mostly Korean.
