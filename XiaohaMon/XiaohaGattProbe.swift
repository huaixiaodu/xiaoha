// XiaohaGattProbe.swift
// XiaohaMon - 小哈电量助手
//
// 小哈电池 GATT 探测器（协议逆向工具）：
//   连接已绑定电池 → 枚举全部 GATT 服务/特征 → 可读特征逐个读值（hex），
//   可 notify 特征订阅 2.5 秒收包（hex）——用于定位电池电压/电流/压差的
//   真实数据通道（哈啰云端 sell.* 接口对普通租赁用户 code 100 无权限）。
//
// 设计要点：
//   - 独立 CBCentralManager 实例，不触碰 CoreBluetoothBMS 的扫描/BMS 通道
//   - 回调状态机推进（无 continuation，规避 CoreBluetooth 委托与并发模型冲突）
//   - 每步 watchdog 超时保护，总时长 45 秒兜底，任何异常都以报告形式落地
//
// SPDX-License-Identifier: GPL-3.0-only

import CoreBluetooth
import Foundation

public final class XiaohaGattProbe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    public static let shared = XiaohaGattProbe()

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var pendingDeviceID: String?

    /// 每行报告（主线程回调）。
    private var onLine: ((String) -> Void)?
    /// 探测结束（connected=false 表示中途失败）。
    private var onFinish: ((Bool) -> Void)?

    // ---- 状态机 ----
    private var services: [CBService] = []
    private var discoveredServices: Set<CBUUID> = []
    private var svcIdx = 0
    private var chrIdx = 0
    private var pendingReadUUID: CBUUID?
    private var notifyChar: CBCharacteristic?
    private var notifyCollected: [(data: Data, ms: TimeInterval)] = []
    private var watchdog: DispatchWorkItem?
    private var deadline: Date = Date()
    private var startedAt = Date()

    private override init() {
        super.init()
    }

    // MARK: - 入口

    /// 开始一次探测。回调均在主线程。
    public func run(deviceID: String, onLine: @escaping (String) -> Void, onFinish: @escaping (Bool) -> Void) {
        guard central == nil else { return }   // 同一时刻只跑一个探测
        self.onLine = onLine
        self.onFinish = onFinish
        self.pendingDeviceID = deviceID
        self.deadline = Date().addingTimeInterval(45)
        self.startedAt = Date()
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        line("── GATT 探测开始 \(df.string(from: Date())) ──")
        armWatchdog()
        let c = CBCentralManager(delegate: self, queue: nil)
        central = c
        if c.state == .poweredOn {
            beginConnect()
        }
        // 其余在 didUpdateState 里推进
    }

    public func cancel() {
        guard central != nil else { return }
        if let p = peripheral, p.state != .disconnected {
            central?.cancelPeripheralConnection(p)
        }
        finish(ok: false)
    }

    // MARK: - 流程

    private func beginConnect() {
        guard let idStr = pendingDeviceID, let uuid = UUID(uuidString: idStr) else {
            line("deviceID 无效（请先在小哈绑定选择器里绑定电池）")
            finish(ok: false)
            return
        }
        guard let p = central?.retrievePeripherals(withIdentifiers: [uuid]).first else {
            line("本机找不到该电池的蓝牙记录。请在电池广播范围内重新绑定一次。")
            finish(ok: false)
            return
        }
        peripheral = p
        p.delegate = self
        line("连接中…")
        central?.connect(p, options: nil)
        armWatchdog()
    }

    private func armWatchdog(_ seconds: TimeInterval = 8) {
        watchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if Date() > self.deadline {
                self.line("（总时长超限，结束探测）")
                self.finish(ok: false)
                return
            }
            if self.notifyChar != nil { return }   // notify 窗口自己收尾，别双重推进
            self.line("（单步超时，跳过）")
            self.advanceChar()
        }
        watchdog = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private func finish(ok: Bool) {
        watchdog?.cancel()
        watchdog = nil
        if let p = peripheral, p.state != .disconnected {
            central?.cancelPeripheralConnection(p)
        }
        peripheral?.delegate = nil
        peripheral = nil
        central = nil
        let cb = onFinish
        onFinish = nil
        onLine = nil
        pendingDeviceID = nil
        cb?(ok)
    }

    private func line(_ s: String) {
        onLine?(s)
    }

    // MARK: 当前特征推进

    private func processCurrentChar() {
        guard let p = peripheral else { return finish(ok: false) }
        // 推进游标：跳过已发现但无特征的服务；未发现的服务先发起特征发现
        while svcIdx < services.count {
            let svc = services[svcIdx]
            if !discoveredServices.contains(svc.uuid) {
                discoveredServices.insert(svc.uuid)
                if svcIdx > 0 { line("") }
                line("SVC \(svc.uuid.uuidString)")
                p.discoverCharacteristics(nil, for: svc)
                armWatchdog(6)
                return   // 等didDiscoverCharacteristicsFor 回调
            }
            if chrIdx >= (svc.characteristics?.count ?? 0) {
                svcIdx += 1
                chrIdx = 0
                continue
            }
            break
        }
        guard svcIdx < services.count else {
            line("")
            line("── 探测完成 ──")
            finish(ok: true)
            return
        }
        guard let ch = services[svcIdx].characteristics?[chrIdx] else {
            advanceChar()
            return
        }
        line("  CHR \(ch.uuid.uuidString) [\(propsText(ch))]")
        if ch.properties.contains(.read) {
            pendingReadUUID = ch.uuid
            p.readValue(for: ch)
            armWatchdog(4)
            return
        }
        if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
            startNotifyWindow(ch)
            return
        }
        advanceChar()
    }

    private func startNotifyWindow(_ ch: CBCharacteristic) {
        guard let p = peripheral else { return finish(ok: false) }
        notifyChar = ch
        notifyCollected = []
        p.setNotifyValue(true, for: ch)
        line("      ↳ 订阅 2.5 秒收包…")
        armWatchdog(4)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.notifyChar == ch else { return }
            self.peripheral?.setNotifyValue(false, for: ch)
            for (i, pkt) in self.notifyCollected.enumerated() {
                self.line("      ↳ #\(i + 1) [\(pkt.data.count)B @+\(String(format: "%.0f", pkt.ms))] " + self.hex(pkt.data))
            }
            if self.notifyCollected.isEmpty {
                self.line("      ↳ （2.5 秒内无包）")
            }
            self.notifyChar = nil
            self.advanceChar()
        }
    }

    private func advanceChar() {
        chrIdx += 1
        processCurrentChar()
    }

    private func propsText(_ ch: CBCharacteristic) -> String {
        var s = ""
        if ch.properties.contains(.read) { s += "R" }
        if ch.properties.contains(.write) { s += "W" }
        if ch.properties.contains(.writeWithoutResponse) { s += "w" }
        if ch.properties.contains(.notify) { s += "N" }
        if ch.properties.contains(.indicate) { s += "I" }
        return s.isEmpty ? "-" : s
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central == self.central else { return }
        switch central.state {
        case .poweredOn:
            beginConnect()
        case .poweredOff, .unauthorized, .unsupported:
            line("蓝牙适配器不可用（\(central.state.rawValue)）")
            finish(ok: false)
        default:
            break
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == self.peripheral else { return }
        line("已连接，服务发现中…")
        peripheral.discoverServices(nil)
        armWatchdog(6)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        line("连接失败：\(error?.localizedDescription ?? "未知错误")。电池休眠或不在范围内时不接受连接。")
        finish(ok: false)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        if onFinish != nil {
            line("连接断开\(error.map { "：\($0.localizedDescription)" } ?? "")")
            finish(ok: false)
        }
    }

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == self.peripheral else { return }
        if let error { line("服务发现错误：\(error.localizedDescription)") }
        services = peripheral.services ?? []
        line("发现 \(services.count) 个服务")
        svcIdx = 0
        chrIdx = 0
        discoveredServices.removeAll()
        processCurrentChar()
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral == self.peripheral,
              svcIdx < services.count, service == services[svcIdx] else { return }
        if let error { line("特征发现错误：\(error.localizedDescription)") }
        watchdog?.cancel()   // 回调到了，取消单步超时继续流程
        processCurrentChar()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral else { return }
        watchdog?.cancel()
        // notify 收包
        if let nc = notifyChar, characteristic == nc {
            if let error {
                line("      ↳ notify 错误：\(error.localizedDescription)")
                return
            }
            guard let v = characteristic.value else { return }
            notifyCollected.append((data: v, ms: -startedAt.timeIntervalSinceNow * 1000))
            return
        }
        // read 结果
        if let want = pendingReadUUID, characteristic.uuid == want {
            pendingReadUUID = nil
            if let error {
                line("      ↳ 读失败：\(error.localizedDescription)")
            } else if let v = characteristic.value {
                line("      ↳ read[\(v.count)B] " + hex(v))
            }
            advanceChar()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral else { return }
        if let error {
            line("      ↳ 订阅失败（\(characteristic.uuid)）：\(error.localizedDescription)")
        }
    }
}
