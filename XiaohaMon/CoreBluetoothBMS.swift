// CoreBluetoothBMS.swift
// XiaohaMon - 小哈电量助手
//
// 统一的 CoreBluetooth 中央管理器，承担两个角色：
//  1. BMSBLETransport 的真实实现 —— 为 Vendor 层的 SmartBMSBLEClient 提供
//     扫描 / 连接 / notify / write / 多通道回退能力（严格只读）。
//  2. 小哈锂电广播被动扫描器 —— 周期性开启 4 秒扫描窗口，解析 `HBB...SOCxxx`
//     广播名，实现绑定匹配、防串台切换与锁屏后台过滤扫描。
//
// 设计参照 NinebotDash 的 CoreBluetoothTransport（GPL-3.0）。
// SPDX-License-Identifier: GPL-3.0-only

import CoreBluetooth
import Foundation

public final class CoreBluetoothBMS: NSObject, BMSBLETransport, CBCentralManagerDelegate, CBPeripheralDelegate {

    // MARK: - BMSBLETransport 回调

    public var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)?
    public var onConnected: ((String, String, String?) -> Void)?
    public var onDisconnected: ((String?) -> Void)?
    public var onNotification: ((Data) -> Void)?
    public var onLog: ((String) -> Void)?

    // MARK: - 小哈广播回调

    /// 通过绑定过滤后的实时电量读数（驱动仪表显示）。
    public var onXiaohaReading: ((XiaohaBatteryReading) -> Void)?
    /// 扫描窗口内所有合法小哈广播（供绑定选择器列出附近电池）。
    public var onXiaohaDevice: ((XiaohaBatteryReading) -> Void)?

    // MARK: - 内部状态（全部 confined 到 bleQueue）

    private let bleQueue = DispatchQueue(label: "XiaohaMon.ble", qos: .userInitiated)
    private var central: CBCentralManager!
    private var stateLock = NSLock()
    private var _adapterState: BLEAdapterState = .unknown

    private var peripherals: [UUID: CBPeripheral] = [:]
    private var nameCache: [UUID: String] = [:]

    // ---- BMS 连接状态 ----
    private var bmsWantsConnect = false
    private var bmsTargetID: String?
    private var bmsNameHint: String = ""
    private var bmsProfile: BMSBLEProfile?
    private var bmsPeripheral: CBPeripheral?
    private var bmsDiscoveryActive = false
    private var bmsServiceRecords: [(serviceUUID: String, endpoints: [BMSBLEEndpoints], chars: [CBCharacteristic])] = []
    private var bmsEndpointIndex = 0
    private var bmsNotifyChar: CBCharacteristic?
    private var bmsWriteChar: CBCharacteristic?
    private var bmsActiveServiceUUID: String?

    // ---- 小哈扫描状态 ----
    private var xiaohaEnabled = false
    private var xiaohaIntervalSec: TimeInterval = 20.0
    private var xiaohaBoundPrefix: String?
    private var xiaohaBoundDeviceID: String?
    private var xiaohaCycleTimer: DispatchSourceTimer?
    private var xiaohaWindowStop: DispatchWorkItem?
    private var xiaohaWindowActive = false
    private var xiaohaBestInWindow: XiaohaBatteryReading?
    private var windowPublishedCurrentPrefix = false
    private var lastPublishedXiaohaPrefix: String?
    private var lastPublishedXiaohaRssi: Int = Int.min
    private var lastPublishedXiaohaUptime: TimeInterval = 0
    private var xiaohaKnownServiceUUIDs: [CBUUID] = []
    private var xiaohaPickerActive = false
    private var appInBackground = false

    // ---- 扫描去重 ----
    private var isScanActive = false
    private var scanWithDuplicates = false
    private var activeScanServiceUUIDs: [CBUUID]?

    // MARK: - 初始化

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: bleQueue)
    }

    /// 线程安全的适配器状态读取（UI 定时轮询）。
    public var adapterState: BLEAdapterState {
        stateLock.withLock { _adapterState }
    }

    private func setAdapterState(_ s: BLEAdapterState) {
        stateLock.withLock { _adapterState = s }
    }

    // MARK: - BMSBLETransport API

    public func startScan() {
        bleQueue.async { [weak self] in
            guard let self, self.central.state == .poweredOn else { return }
            self.bmsDiscoveryActive = true
            self.emitLog("开始扫描附近的 BMS / 计量模块…")
            self.syncScan(force: true)
        }
    }

    public func stopScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.bmsDiscoveryActive = false
            self.syncScan()
        }
    }

    public func connect(deviceID: String?, nameHint: String, profile: BMSBLEProfile) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.bmsWantsConnect = true
            self.bmsTargetID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.bmsNameHint = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            self.bmsProfile = profile
            self.bmsDiscoveryActive = self.bmsTargetID == nil

            // 已连接到同一目标：直接重建通道，避免无谓的断开
            if let p = self.bmsPeripheral, p.state == .connected,
               self.bmsTargetID == nil || p.identifier.uuidString.caseInsensitiveCompare(self.bmsTargetID!) == .orderedSame {
                self.rebuildEndpointQueueAndActivate()
                return
            }
            if let p = self.bmsPeripheral, p.state != .disconnected {
                self.teardownGATTState()
                self.central.cancelPeripheralConnection(p)
                self.bmsPeripheral = nil
            }
            self.beginBMSConnectOnQueue()
        }
    }

    public func disconnect() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.bmsWantsConnect = false
            self.bmsDiscoveryActive = false
            self.teardownGATTState()
            if let p = self.bmsPeripheral {
                self.central.cancelPeripheralConnection(p)
                self.bmsPeripheral = nil
            }
            self.syncScan()
        }
    }

    public func write(_ data: Data, preferWithResponse: Bool) {
        bleQueue.async { [weak self] in
            guard let self, let char = self.bmsWriteChar, char.properties.contains(.write) || char.properties.contains(.writeWithoutResponse) else { return }
            if preferWithResponse, char.properties.contains(.write) {
                self.bmsPeripheral?.writeValue(data, for: char, type: .withResponse)
            } else if char.properties.contains(.writeWithoutResponse) {
                self.bmsPeripheral?.writeValue(data, for: char, type: .withoutResponse)
            } else {
                self.bmsPeripheral?.writeValue(data, for: char, type: .withResponse)
            }
        }
    }

    /// 切换到同一连接上的下一组读通道（client 超时回退用）。
    public func tryNextReadChannel() -> Bool {
        bleQueue.sync { [weak self] in
            guard let self else { return false }
            let next = self.bmsEndpointIndex + 1
            let total = self.bmsServiceRecords.reduce(0) { $0 + $1.endpoints.count }
            guard next < total else { return false }
            self.activateEndpointOnQueue(next)
            return true
        }
    }

    // MARK: - 小哈扫描配置 API

    public func configureXiaoha(enabled: Bool, intervalSec: Double, boundPrefix: String?, boundDeviceID: String?) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let newPrefix = boundPrefix?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().nilIfEmpty
            let newDeviceID = boundDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let bindingChanged = (self.xiaohaBoundPrefix != newPrefix) || (self.xiaohaBoundDeviceID != newDeviceID)
            self.xiaohaEnabled = enabled
            self.xiaohaIntervalSec = min(max(intervalSec, 15.0), 60.0)
            self.xiaohaBoundPrefix = newPrefix
            self.xiaohaBoundDeviceID = newDeviceID
            if bindingChanged {
                self.lastPublishedXiaohaPrefix = nil
                self.lastPublishedXiaohaRssi = Int.min
                self.lastPublishedXiaohaUptime = 0
            }
            self.rebuildXiaohaCycleTimerOnQueue(fireImmediately: true)
            self.syncScan()
        }
    }

    public func setAppInBackground(_ background: Bool) {
        bleQueue.async { [weak self] in
            guard let self, self.appInBackground != background else { return }
            self.appInBackground = background
            self.syncScan(force: true)
        }
    }

    public func setXiaohaPickerActive(_ active: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.xiaohaPickerActive = active
            if active {
                self.beginXiaohaWindowOnQueue()
            } else {
                self.endXiaohaWindowOnQueue()
            }
        }
    }

    public func triggerXiaohaScanNow() {
        bleQueue.async { [weak self] in
            guard let self, self.xiaohaEnabled else { return }
            self.beginXiaohaWindowOnQueue()
        }
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let newState: BLEAdapterState
        switch central.state {
        case .poweredOn: newState = .poweredOn
        case .poweredOff: newState = .poweredOff
        case .unauthorized: newState = .unauthorized
        case .unsupported: newState = .unsupported
        default: newState = .unknown
        }
        setAdapterState(newState)
        emitLog("蓝牙适配器状态：\(newState == .poweredOn ? "已开启" : newState == .poweredOff ? "已关闭" : "不可用(\(central.state.rawValue))")")

        if newState == .poweredOn {
            rebuildXiaohaCycleTimerOnQueue(fireImmediately: true)
            if bmsWantsConnect, bmsPeripheral == nil {
                beginBMSConnectOnQueue()
            }
            syncScan(force: true)
        } else {
            stopXiaohaCycleTimerOnQueue()
            if bmsWantsConnect || bmsPeripheral != nil {
                teardownGATTState()
                bmsPeripheral = nil
                onDisconnected?("蓝牙适配器不可用")
            }
            if central.isScanning { central.stopScan() }
            isScanActive = false
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        peripherals[peripheral.identifier] = peripheral

        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cached = nameCache[peripheral.identifier] ?? ""
        let trimmed = !advName.isEmpty ? advName : (!cached.isEmpty ? cached : (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        if !advName.isEmpty {
            nameCache[peripheral.identifier] = advName
        }

        var serviceUUIDs: [CBUUID] = []
        var seen = Set<CBUUID>()
        func add(_ list: [CBUUID]) {
            for u in list where seen.insert(u).inserted { serviceUUIDs.append(u) }
        }
        add(advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
        add(advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            add(Array(serviceData.keys))
        }
        let serviceStrings = serviceUUIDs.map(\.uuidString)

        var mfgIDs: [UInt16] = []
        var mfgHex: String?
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, mfg.count >= 2 {
            mfgIDs.append(UInt16(mfg[mfg.startIndex]) | (UInt16(mfg[mfg.startIndex + 1]) << 8))
            mfgHex = mfg.map { String(format: "%02X", $0) }.joined()
        }
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? true
        let hasNUS = serviceStrings.contains { BMSChecksum.uuidMatches($0, expected: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E") }

        let device = BLEDiscoveredDevice(
            id: peripheral.identifier.uuidString,
            name: trimmed,
            rssi: RSSI.intValue,
            advertisesNUS: hasNUS,
            advertisedServiceUUIDs: serviceStrings,
            manufacturerIDs: mfgIDs,
            manufacturerDataHex: mfgHex,
            isConnectable: isConnectable,
            nameSource: advName.isEmpty ? .cached : .advertised
        )

        // 1) 小哈广播解析（无论是否处于扫描窗口，解析结果都用于捕获 Service UUID）
        let xiaohaReading = XiaohaAdvertisementParser.parse(
            name: trimmed,
            deviceID: peripheral.identifier.uuidString,
            rssi: RSSI.intValue,
            advertisedServiceUUIDs: serviceStrings
        )
        if let xh = xiaohaReading {
            if xiaohaEnabled || xiaohaPickerActive {
                for u in serviceUUIDs where !xiaohaKnownServiceUUIDs.contains(u) && xiaohaKnownServiceUUIDs.count < 16 {
                    xiaohaKnownServiceUUIDs.append(u)
                }
                onXiaohaDevice?(xh)
            }
            if xiaohaEnabled, XiaohaAdvertisementParser.matchesBinding(xh, boundPrefix: xiaohaBoundPrefix, boundDeviceID: xiaohaBoundDeviceID) {
                let hasExplicitBind = (xiaohaBoundPrefix?.isEmpty == false) || (xiaohaBoundDeviceID?.isEmpty == false)
                if hasExplicitBind {
                    publishXiaohaReadingOnQueue(xh)
                    if xiaohaWindowActive { endXiaohaWindowOnQueue() }
                } else if let cur = lastPublishedXiaohaPrefix, xh.devicePrefix == cur {
                    windowPublishedCurrentPrefix = true
                    publishXiaohaReadingOnQueue(xh)
                } else {
                    if xiaohaBestInWindow == nil || xh.rssi > (xiaohaBestInWindow?.rssi ?? Int.min) {
                        xiaohaBestInWindow = xh
                    }
                    if !xiaohaWindowActive, shouldAcceptUnboundXiaohaCandidate(xh, now: ProcessInfo.processInfo.systemUptime) {
                        publishXiaohaReadingOnQueue(xh)
                    }
                }
            }
        }

        // 2) BMS 发现 / 名称匹配（NUS 车机与小哈广播设备绝不进入 BMS 选择器）
        if bmsDiscoveryActive, !device.advertisesNUS, xiaohaReading == nil {
            if bmsDiscoveryMatch(device) {
                bmsDiscoveryActive = false
                emitLog("扫描命中目标 BMS \(trimmed.isEmpty ? device.id : trimmed)（RSSI=\(RSSI.intValue) dBm），正在建链…")
                syncScan()
                initiateBMSConnection(peripheral)
            } else {
                onDiscoveredDevice?(device)
            }
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == bmsPeripheral || bmsPeripheral == nil else { return }
        bmsPeripheral = peripheral
        peripheral.delegate = self
        emitLog("GATT 已连接 \(peripheralName(peripheral))，正在发现服务…")
        peripheral.discoverServices(nil)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == bmsPeripheral else { return }
        teardownGATTState()
        bmsPeripheral = nil
        onDisconnected?(error.map { "连接失败：\($0.localizedDescription)" } ?? "连接失败")
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == bmsPeripheral else { return }
        teardownGATTState()
        bmsPeripheral = nil
        onDisconnected?(error.map { "连接中断：\($0.localizedDescription)" } ?? "连接中断")
    }

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == bmsPeripheral else { return }
        if let error { emitLog("服务发现失败：\(error.localizedDescription)") }
        guard let services = peripheral.services, !services.isEmpty else {
            emitLog("未发现任何 GATT 服务")
            return
        }
        let candidateSet = Set((bmsProfile?.allCandidateServiceUUIDs ?? []).map { BMSChecksum.normalizeUUID($0) })
        var anyCandidate = false
        for service in services {
            let norm = BMSChecksum.normalizeUUID(service.uuid.uuidString)
            if candidateSet.contains(norm) { anyCandidate = true }
        }
        for service in services {
            let norm = BMSChecksum.normalizeUUID(service.uuid.uuidString)
            if candidateSet.contains(norm) || !anyCandidate {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
        if !anyCandidate {
            emitLog("警告：未匹配到协议声明的服务 UUID，已尝试探测全部服务")
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral == bmsPeripheral else { return }
        let chars: [CBCharacteristic] = service.characteristics ?? []
        let abstract = chars.map { BMSBLECharacteristic(uuid: $0.uuid.uuidString, canWrite: $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse), canNotify: $0.properties.contains(.notify)) }
        let endpoints = bmsProfile?.endpoints(forService: service.uuid.uuidString, characteristics: abstract) ?? []
        guard !endpoints.isEmpty else { return }
        bmsServiceRecords.append((serviceUUID: service.uuid.uuidString, endpoints: endpoints, chars: chars))
        rebuildEndpointQueueAndActivate()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == bmsPeripheral else { return }
        if let error {
            emitLog("订阅 notify 失败（\(characteristic.uuid)）：\(error.localizedDescription)")
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            emitLog("写入失败（\(characteristic.uuid)）：\(error.localizedDescription)")
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == bmsPeripheral, characteristic == bmsNotifyChar, let value = characteristic.value, !value.isEmpty else { return }
        if let error {
            emitLog("notify 读取失败：\(error.localizedDescription)")
            return
        }
        onNotification?(value)
    }

    // MARK: - BMS 连接私有流程

    private func beginBMSConnectOnQueue() {
        guard central.state == .poweredOn else {
            onDisconnected?("蓝牙未就绪，稍后自动重试")
            return
        }
        // 1) 已知 deviceID → 直接重连（iOS 允许不经扫描恢复连接）
        if let idStr = bmsTargetID, let uuid = UUID(uuidString: idStr),
           let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            bmsPeripheral = p
            peripherals[p.identifier] = p
            central.connect(p, options: nil)
            return
        }
        // 2) 无 deviceID → 扫描按名称匹配
        bmsDiscoveryActive = true
        syncScan(force: true)
    }

    private func bmsDiscoveryMatch(_ device: BLEDiscoveredDevice) -> Bool {
        guard let profile = bmsProfile else { return false }
        let uuidMatch = device.advertisedServiceUUIDs.contains { raw in
            profile.allCandidateServiceUUIDs.contains { BMSChecksum.uuidMatches(raw, expected: $0) }
        }
        let hint = bmsNameHint.uppercased()
        let nameMatch = !hint.isEmpty && device.name.uppercased() == hint
        return uuidMatch || nameMatch
    }

    private func initiateBMSConnection(_ peripheral: CBPeripheral) {
        bmsPeripheral = peripheral
        peripherals[peripheral.identifier] = peripheral
        central.connect(peripheral, options: nil)
    }

    private func rebuildEndpointQueueAndActivate() {
        let total = bmsServiceRecords.reduce(0) { $0 + $1.endpoints.count }
        guard total > 0 else { return }
        if bmsEndpointIndex >= total { bmsEndpointIndex = 0 }
        activateEndpointOnQueue(bmsEndpointIndex)
    }

    private func activateEndpointOnQueue(_ index: Int) {
        guard let peripheral = bmsPeripheral else { return }
        var cursor = index
        for record in bmsServiceRecords {
            guard cursor < record.endpoints.count else {
                cursor -= record.endpoints.count
                continue
            }
            let ep = record.endpoints[cursor]
            var notifyChar: CBCharacteristic?
            var writeChar: CBCharacteristic?
            if ep.notify >= 0, ep.notify < record.chars.count { notifyChar = record.chars[ep.notify] }
            if let wi = ep.write, wi >= 0, wi < record.chars.count { writeChar = record.chars[wi] }
            guard let notify = notifyChar else { return }
            bmsEndpointIndex = index
            bmsNotifyChar = notify
            bmsWriteChar = writeChar ?? notify
            bmsActiveServiceUUID = record.serviceUUID
            peripheral.setNotifyValue(true, for: notify)
            emitLog("BMS 通道就绪（服务=\(record.serviceUUID) notify=\(notify.uuid) write=\(bmsWriteChar!.uuid)）")
            onConnected?(peripheralName(peripheral), peripheral.identifier.uuidString, record.serviceUUID)
            return
        }
    }

    private func teardownGATTState() {
        bmsServiceRecords.removeAll()
        bmsEndpointIndex = 0
        bmsNotifyChar = nil
        bmsWriteChar = nil
        bmsActiveServiceUUID = nil
    }

    private func peripheralName(_ p: CBPeripheral) -> String {
        let adv = nameCache[p.identifier] ?? ""
        let raw = !adv.isEmpty ? adv : (p.name ?? "")
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 小哈扫描窗口

    private func rebuildXiaohaCycleTimerOnQueue(fireImmediately: Bool) {
        xiaohaCycleTimer?.cancel()
        xiaohaCycleTimer = nil
        guard xiaohaEnabled else { return }
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        let start = fireImmediately ? DispatchTime.now() : DispatchTime.now() + xiaohaIntervalSec
        timer.schedule(deadline: start, repeating: xiaohaIntervalSec, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.beginXiaohaWindowOnQueue()
        }
        timer.resume()
        xiaohaCycleTimer = timer
    }

    private func stopXiaohaCycleTimerOnQueue() {
        xiaohaCycleTimer?.cancel()
        xiaohaCycleTimer = nil
        endXiaohaWindowOnQueue()
    }

    private func beginXiaohaWindowOnQueue() {
        guard xiaohaEnabled || xiaohaPickerActive, central.state == .poweredOn else { return }
        xiaohaWindowStop?.cancel()
        xiaohaBestInWindow = nil
        windowPublishedCurrentPrefix = false
        xiaohaWindowActive = true
        syncScan(force: true)
        let stop = DispatchWorkItem { [weak self] in
            self?.endXiaohaWindowOnQueue()
        }
        xiaohaWindowStop = stop
        // 4 秒窗口；命中绑定设备时提前收窗，减少对 2.4GHz 的占用
        bleQueue.asyncAfter(deadline: .now() + 4.0, execute: stop)
    }

    private func endXiaohaWindowOnQueue() {
        xiaohaWindowStop?.cancel()
        xiaohaWindowStop = nil
        let wasActive = xiaohaWindowActive
        let best = xiaohaBestInWindow
        let publishedCurrent = windowPublishedCurrentPrefix
        // 绑定选择器打开期间保持连续扫描
        if xiaohaPickerActive {
            xiaohaWindowActive = true
            let stop = DispatchWorkItem { [weak self] in
                self?.endXiaohaWindowOnQueue()
            }
            xiaohaWindowStop = stop
            bleQueue.asyncAfter(deadline: .now() + 4.0, execute: stop)
            return
        }
        xiaohaWindowActive = false
        xiaohaBestInWindow = nil
        windowPublishedCurrentPrefix = false

        let hasExplicitBind = (xiaohaBoundPrefix?.isEmpty == false) || (xiaohaBoundDeviceID?.isEmpty == false)
        if wasActive && !hasExplicitBind && !publishedCurrent, let candidate = best {
            if shouldAcceptUnboundXiaohaCandidate(candidate, now: ProcessInfo.processInfo.systemUptime) {
                publishXiaohaReadingOnQueue(candidate)
            }
        }
        syncScan()
    }

    private func shouldAcceptUnboundXiaohaCandidate(_ candidate: XiaohaBatteryReading, now: TimeInterval) -> Bool {
        guard let currentPrefix = lastPublishedXiaohaPrefix else { return true }
        if candidate.devicePrefix == currentPrefix { return true }
        // 防串台：换电池要求近距离强信号 + 旧电池消失超过 60s 或信号明显更强（+8dB）
        guard candidate.rssi >= -72 else { return false }
        let oldMissing = (now - lastPublishedXiaohaUptime) > 60.0
        let clearlyCloser = candidate.rssi >= (lastPublishedXiaohaRssi + 8)
        return oldMissing || clearlyCloser
    }

    private func publishXiaohaReadingOnQueue(_ reading: XiaohaBatteryReading) {
        lastPublishedXiaohaPrefix = reading.devicePrefix
        lastPublishedXiaohaRssi = reading.rssi
        lastPublishedXiaohaUptime = reading.observedUptime
        onXiaohaReading?(reading)
    }

    // MARK: - 统一扫描调度

    private func syncScan(force: Bool = false) {
        guard central.state == .poweredOn else { return }
        let wantScan = bmsDiscoveryActive || xiaohaWindowActive
        if !wantScan {
            if central.isScanning || isScanActive {
                central.stopScan()
            }
            isScanActive = false
            scanWithDuplicates = false
            activeScanServiceUUIDs = nil
            return
        }
        // iOS 后台不允许无过滤扫描；用已捕获的小哈 Service UUID + BMS 候选服务过滤
        var filter: [CBUUID]?
        if appInBackground {
            var uuids: [CBUUID] = []
            if xiaohaWindowActive {
                for u in xiaohaKnownServiceUUIDs where !uuids.contains(u) { uuids.append(u) }
            }
            if bmsDiscoveryActive, let profile = bmsProfile {
                for raw in profile.allCandidateServiceUUIDs {
                    let u = CBUUID(string: raw)
                    if !uuids.contains(u) { uuids.append(u) }
                }
            }
            filter = uuids.isEmpty ? nil : uuids
        }
        let duplicates = xiaohaWindowActive
        if !force, central.isScanning, isScanActive,
           scanWithDuplicates == duplicates, activeScanServiceUUIDs == filter {
            return
        }
        if central.isScanning || isScanActive {
            central.stopScan()
        }
        isScanActive = true
        scanWithDuplicates = duplicates
        activeScanServiceUUIDs = filter
        central.scanForPeripherals(withServices: filter, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: duplicates
        ])
    }

    // MARK: - 日志

    private func emitLog(_ message: String) {
        onLog?(message)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
