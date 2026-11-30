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
xcodebuild test -scheme AlgorigoBleLibrary -destination 'platform=iOS Simulator,name=<device>'   # run on a package-only copy, see below
```

`RequestQueueTests` covers the global request queue: order, one in flight, cancelling pending vs in-flight requests, idempotent `done`, 200 concurrent enqueues, and 10,000 synchronously failing requests. `AtomicValueTests` checks the take-once of a pending request (plus `ResponseTimeoutTests` for the default 3 s / 15 s limits), and `WriteWithoutResponseTests` the buffer-ready wait of `writeCharacteristicWithoutResponse`. The workspace's auto-created scheme has no test action, so run `xcodebuild test` on a copy of the repo without `AlgorigoBleLibrary.xcworkspace` and `App/`. There, Xcode generates a package scheme with tests (the test files are also listed in the framework project's test bundle). Everything that touches `CBPeripheral` still needs a physical device with BLE peripherals.

**Adding a source file.** SwiftPM includes Swift files under the target path in `Package.swift`. The framework Xcode project uses explicit file references, so add the file to its target too (as `RequestQueue.swift` and `RequestQueueTests.swift` were). Keep its package requirements aligned with `Package.swift`.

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
- `connect(autoConnect:)` connects and then runs a full service and characteristic discovery. Discovery completes, and the state becomes CONNECTED, only after every discovered service's `didDiscoverCharacteristicsFor` has arrived; an error counts as arrived. `pendingServiceDiscoveries` tracks services by object identity, so late callbacks from an earlier connection are ignored. Previously CONNECTED came right after service discovery, and a first command could fail with `noElements` inside `getCharacteristic`'s 1 s window. A service-discovery error, or no services, still completes discovery immediately. Disposing the subscription before it completes disconnects. With `autoConnect: true`, the manager reconnects after an unexpected disconnect and re-runs discovery (`onReconnected`).
- `readCharacteristic` / `writeCharacteristic` return `Single<Data>`. **All reads and writes across all devices go through one static FIFO (`BleDevice.requestQueue`, a `RequestQueue`), with one operation in flight globally.**
  - `RequestQueue` starts a request only when nothing is in flight; the check and the start happen under one lock.
  - Disposing a request that is still **pending** removes it, so it never runs. A cancelled write is never sent.
  - An **in-flight** request frees the queue only when its GATT work ends (its `done` is called on success, failure, or timeout), not when the subscriber disposes. The old `pushQueue` started the next operation on every dispose, so GATT operations could overlap.
  - Synchronously finishing requests are drained in a loop, not recursively.
  - Each operation has a 1 s characteristic-lookup window, a response timeout (default `BleDevice.defaultResponseTimeout` = 3 s; per call via `readCharacteristic(uuid:timeout:)` / `writeCharacteristic(uuid:data:timeout:)`), and an overall limit of response timeout + `requestOverheadSeconds` (12 s; 15 s with the default, including the wait for a settled connection state), so one stuck device can't stall the global queue.
  - The response callbacks take the pending request out of `characteristicDic` in one `acquire { removeValue }` (`takePendingRequest`), so the check and the removal can't interleave with another thread.
  - `readCharacteristic`/`writeCharacteristic` write `.withResponse`. `writeCharacteristicWithoutResponse(uuid:data:timeout:)` writes `.withoutResponse` and succeeds right after the write (no delivery guarantee). If CoreBluetooth's buffer is full (`canSendWriteWithoutResponse == false`) it waits for `peripheralIsReady(toSendWriteWithoutResponse:)` up to the timeout (`waitUntilReadyToSend`, which subscribes to the signal before checking). A characteristic without the `.writeWithoutResponse` property fails with `WriteWithoutResponseNotSupportedError`. It still goes through the global queue.
- `setupNotification(uuid:)` returns `Observable<Observable<Data>>`. The outer stream emits only after `peripheral(_:didUpdateNotificationStateFor:error:)` confirms the CCCD write. A CoreBluetooth error, or no callback within 3 s, errors the outer stream. The inner stream carries the values. Notifications are disabled when the last subscriber disposes.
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
- The sample app `App/App/ViewController.swift` prompts for the Wi-Fi SSID and password (`promptWifiCredentials`) before provisioning. It used to hardcode a real test network's credentials, which remain in git history. Never add credentials to the sample.
- `.gitignore` lists `*.xcworkspacedata` and `Package.resolved`, but the workspace's copies are already tracked, so edits to them still show up in diffs.

## Releasing

Git-flow: `master`, `develop`, `release/X.Y.Z`, `feature/*`. A release commit `version name X.Y.Z` updates two places:
- `AlgorigoBleLibrary.version` in `AlgorigoBleLibrary/AlgorigoBleLibrary/AlgorigoBleLibrary.swift`.
- The `version name :` line in `README.md`.

Use the bare release version as the Git tag (for example, `0.2.7`). Commit messages are mostly Korean.
