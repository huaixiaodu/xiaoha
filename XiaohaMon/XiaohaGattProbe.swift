// XiaohaGattProbe.swift
// XiaohaMon - 小哈电量助手
//
// 小哈电池 BLE 协议逆向工具（两个模式）：
//
//   模式 A「GATT 探测」：连接已绑定电池 → 枚举全部 GATT 服务/特征 →
//     可读特征逐个读值（hex），可 notify 特征订阅收包（hex）；
//     枚举结束后对 Write 特征（实测 8901 [WN]）自动发射一组候选命令帧，
//     逐帧收集 notify 响应 —— 定位电压/电流/压差的真实数据通道。
//     实测 GATT 拓扑（2026-12-25）：SVC 8900 { 8901[WN] 8902/03/04[R] 8905[RN] }，
//     连接后 8901 主动推送 17B 全 0x5A（疑似同步/空闲帧），read 特征全 00
//     ——数据必须"写命令触发 → notify 返回"。
//
//   模式 B「广播抓包」：扫描数秒，dump 名字含 HBB/XH 的设备广播原始字段
//     （manufacturer data / service UUIDs / txPower）。SOC 已知在广播名里，
//     电压/电流也可能走广播，先看广播成本最低。
//
// 设计要点：
//   - 独立 CBCentralManager 实例，不触碰 CoreBluetoothBMS 的扫描/BMS 通道
//   - 回调状态机推进（无 continuation，规避 CoreBluetooth 委托与并发模型冲突）
//   - 单特征 read+notify 两个子步骤都执行（修：此前 read 后直接跳下一个特征，
//     导致 8905[RN] 的 notify 订阅被跳过）
//   - 每步 watchdog 超时保护，GATT 模式总时长 75 秒兜底，异常全部落地为报告
//
// SPDX-License-Identifier: GPL-3.0-only

import CoreBluetooth
import Foundation

public final class XiaohaGattProbe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    public static let shared = XiaohaGattProbe()

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var pendingDeviceID: String?

    /// 每行报告（回调后由调用方切主线程）。
    private var onLine: ((String) -> Void)?
    /// 探测结束（connected=false 表示中途失败）。
    private var onFinish: ((Bool) -> Void)?

    // ---- 模式 ----
    private enum Mode { case gatt, adv }
    private var mode: Mode = .gatt

    // ---- GATT 状态机 ----
    private var services: [CBService] = []
    private var discoveredServices: Set<CBUUID> = []
    private var svcIdx = 0
    private var chrIdx = 0
    /// 单特征子步骤：0=read（如有），1=notify（如有）
    private var subPhase = 0
    private var pendingReadUUID: CBUUID?
    private var notifyChar: CBCharacteristic?
    private var notifyCollected: [(data: Data, ms: TimeInterval)] = []
    private var watchdog: DispatchWorkItem?
    private var deadline: Date = Date()
    private var startedAt = Date()

    // ---- 写探测状态 ----
    private var writeProbeChar: CBCharacteristic?
    private var writeProbeActive = false
    /// 写探测是否已执行过（防止重复进入；枚举完成的判断用它）
    private var writeProbeFinished = false
    /// 枚举中遇到的所有可订阅特征（写探测时全部订阅——响应可能不从写特征回来）
    private var notifyCandidates: [CBCharacteristic] = []
    private var writeQueue: [Data] = []
    private var writeIdx = 0
    /// 当前帧响应窗口内的 "CHR uuid | hex" → 次数
    private var writeRespDedup: [String: Int] = [:]

    // ---- 广播抓包状态 ----
    private var advSeconds: TimeInterval = 6
    private var advSeen: [String: Int] = [:]
    private var advStartedAt = Date()

    private override init() {
        super.init()
    }

    // MARK: - 入口（模式 A：GATT 探测）

    /// 开始一次 GATT 探测。回调在 bluetooth 队列（调用方负责切主线程）。
    public func run(deviceID: String, onLine: @escaping (String) -> Void, onFinish: @escaping (Bool) -> Void) {
        guard central == nil else { return }   // 同一时刻只跑一个任务
        mode = .gatt
        self.onLine = onLine
        self.onFinish = onFinish
        self.pendingDeviceID = deviceID
        // 写探测约 18 帧 × 0.5s + 枚举/连接，75s 兜底足够
        self.deadline = Date().addingTimeInterval(75)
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

    // MARK: - 入口（模式 B：广播抓包）

    /// 扫描周围电池广播（名字含 HBB/XH），dump 原始 manufacturer data 等字段。
    public func scanAdv(seconds: TimeInterval, onLine: @escaping (String) -> Void, onFinish: @escaping (Bool) -> Void) {
        guard central == nil else { return }
        mode = .adv
        self.onLine = onLine
        self.onFinish = onFinish
        advSeconds = seconds
        advSeen = [:]
        advStartedAt = Date()
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        line("── 广播抓包开始 \(df.string(from: Date()))（\(Int(seconds)) 秒，请靠近电池）──")
        let c = CBCentralManager(delegate: self, queue: nil)
        central = c
        if c.state == .poweredOn {
            startAdvScan()
        }
    }

    public func cancel() {
        guard central != nil else { return }
        if let p = peripheral, p.state != .disconnected {
            central?.cancelPeripheralConnection(p)
        }
        finish(ok: false)
    }

    // MARK: - GATT 流程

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
            if self.notifyChar != nil {
                if self.writeProbeActive {
                    // 写探测靠逐帧定时推进，watchdog 只需周期自旋盯住总时长
                    self.armWatchdog(10)
                }
                return   // notify 窗口/写探测自己收尾，别双重推进
            }
            self.line("（单步超时，跳过）")
            self.advanceStep()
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
        if mode == .adv {
            central?.stopScan()
        }
        peripheral?.delegate = nil
        peripheral = nil
        central = nil
        writeProbeActive = false
        notifyChar = nil
        let cb = onFinish
        onFinish = nil
        onLine = nil
        pendingDeviceID = nil
        cb?(ok)
    }

    private func line(_ s: String) {
        onLine?(s)
    }

    // MARK: 特征推进（read → notify 两个子步骤）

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
                return   // 等 didDiscoverCharacteristicsFor 回调
            }
            if chrIdx >= (svc.characteristics?.count ?? 0) {
                svcIdx += 1
                chrIdx = 0
                continue
            }
            break
        }
        guard svcIdx < services.count else {
            // 枚举结束 → 进入写探测（若发现可写特征），否则完成
            if let w = writeProbeChar, !writeProbeFinished {
                startWriteProbe(w)
            } else {
                line("")
                line("── 探测完成 ──")
                finish(ok: true)
            }
            return
        }
        guard let ch = services[svcIdx].characteristics?[chrIdx] else {
            advanceChar()
            return
        }
        if subPhase == 0 {
            line("  CHR \(ch.uuid.uuidString) [\(propsText(ch))]")
            if ch.properties.contains(.read) {
                pendingReadUUID = ch.uuid
                p.readValue(for: ch)
                armWatchdog(4)
                return
            }
            // 无 read 属性 → 直接进入 notify 子步骤
            advanceToNotifyOrNext(ch)
            return
        }
        advanceToNotifyOrNext(ch)
    }

    /// 判断当前特征是否还有 notify 子步骤，有则订阅，否则推进下一特征。
    private func advanceToNotifyOrNext(_ ch: CBCharacteristic) {
        if subPhase == 0, ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
            subPhase = 1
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
            guard let self, self.notifyChar == ch, !self.writeProbeActive else { return }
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
        subPhase = 0
        chrIdx += 1
        processCurrentChar()
    }

    /// watchdog 用：先尝试把当前特征推进到 notify 子步骤，否则下一特征。
    private func advanceStep() {
        if subPhase == 0, svcIdx < services.count,
           let ch = services[svcIdx].characteristics?[chrIdx],
           ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
            subPhase = 1
            startNotifyWindow(ch)
            return
        }
        advanceChar()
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

    // MARK: - 写探测（候选命令帧 → 收 notify 响应）

    /// 记录枚举过程中遇到的候选：可写特征选一（优先带 notify 的），
    /// 全部 notify/indicate 特征都收进监听名单（写探测时统一订阅）。
    private func markWriteCandidate(_ ch: CBCharacteristic) {
        let writable = ch.properties.contains(.write) || ch.properties.contains(.writeWithoutResponse)
        if writable {
            if writeProbeChar == nil {
                writeProbeChar = ch
            } else if ch.properties.contains(.notify), !(writeProbeChar?.properties.contains(.notify) ?? false) {
                // 后面出现了带 notify 的可写特征 → 更优先
                writeProbeChar = ch
            }
        }
        if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
            if !notifyCandidates.contains(where: { $0.uuid == ch.uuid }) {
                notifyCandidates.append(ch)
            }
        }
    }

    /// 候选命令帧（按假设分组；校验统一为"字节和低 8 位"）。
    private func buildCandidateFrames() -> [Data] {
        var fs: [Data] = []
        func add(_ bytes: UInt8...) { fs.append(Data(bytes)) }
        // 0. 同步回应：电池连上后连发 17B 全 0x5A，先原样回敬试探
        fs.append(Data(repeating: 0x5A, count: 17))
        // 1. 裸单字节命令
        add(0x01); add(0x03); add(0x10); add(0x11)
        // 2. 5A 帧头 + len + cmd + sum8
        add(0x5A, 0x01, 0x01, 0x5C)
        add(0x5A, 0x01, 0x03, 0x5E)
        add(0x5A, 0x02, 0x01, 0x01, 0x5E)
        add(0x5A, 0x02, 0x03, 0x01, 0x60)
        add(0x5A, 0x03, 0x01, 0x01, 0x00, 0x5F)
        // 3. 双 5A 前导
        add(0x5A, 0x5A, 0x01, 0x01, 0xB6)
        // 4. 其他常见帧头
        add(0xA5, 0x01, 0x01, 0xA7)
        add(0xA5, 0x01, 0x03, 0xA9)
        add(0x55, 0x01, 0x01, 0x57)
        add(0xAA, 0x01, 0x01, 0xAC)
        add(0x68, 0x01, 0x01, 0x6A)
        // 5. JBD（小牛系）风格长尾假设
        add(0xDD, 0xA5, 0x03, 0x00, 0xFF, 0xFC, 0x77)
        add(0xDD, 0xA5, 0x04, 0x00, 0xFF, 0xFB, 0x77)
        return fs
    }

    private func startWriteProbe(_ ch: CBCharacteristic) {
        guard let p = peripheral else { return finish(ok: false) }
        writeQueue = buildCandidateFrames()
        writeIdx = 0
        writeProbeActive = true
        notifyChar = ch        // 兼容既有收包路径
        p.setNotifyValue(true, for: ch)
        // 其余 notify 特征全部订阅：协议可能是"写 8901 → 8905 回包"
        for c in notifyCandidates where c != ch {
            p.setNotifyValue(true, for: c)
        }
        line("")
        line("── 写入探测（CHR \(ch.uuid.uuidString)，候选 \(writeQueue.count) 帧，监听 \(notifyCandidates.count) 个通知通道）──")
        armWatchdog(10)   // 写探测逐帧定时推进；此 watchdog 周期自旋只盯总时长
        sendNextFrame()
    }

    private func sendNextFrame() {
        guard let p = peripheral, let ch = writeProbeChar else { return }
        guard writeIdx < writeQueue.count, writeProbeActive else {
            p.setNotifyValue(false, for: ch)
            for c in notifyCandidates where c != ch {
                p.setNotifyValue(false, for: c)
            }
            line("── 写探测结束 ──")
            line("")
            line("── 探测完成 ──")
            writeProbeFinished = true
            finish(ok: true)
            return
        }
        let f = writeQueue[writeIdx]
        writeRespDedup.removeAll()
        p.writeValue(f, for: ch, type: .withResponse)
        line(String(format: "TX#%02d [%dB] %@", writeIdx + 1, f.count, hex(f)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.collectWriteWindow()
        }
    }

    private func collectWriteWindow() {
        guard writeProbeActive else { return }
        if writeRespDedup.isEmpty {
            line("      ↳ （500ms 无响应）")
        } else {
            for (h, c) in writeRespDedup.sorted(by: { $0.key < $1.key }) {
                line("      ↳ RX " + h + (c > 1 ? "（×\(c)）" : ""))
            }
        }
        writeIdx += 1
        sendNextFrame()
    }

    // MARK: - 广播抓包

    private func startAdvScan() {
        central?.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + advSeconds) { [weak self] in
            guard let self, self.mode == .adv, self.central != nil else { return }
            self.central?.stopScan()
            let total = self.advSeen.values.reduce(0, +)
            self.line("── 抓包结束（共 \(total) 包，去重 \(self.advSeen.count) 种）──")
            self.finish(ok: true)
        }
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central == self.central else { return }
        switch central.state {
        case .poweredOn:
            if mode == .gatt {
                beginConnect()
            } else {
                startAdvScan()
            }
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

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard mode == .adv else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let up = name.uppercased()
        if !up.contains("HBB") && !up.contains("XH") { return }   // 只关注电池
        var parts: [String] = []
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            parts.append("MFG " + hex(mfg))
        }
        if let svcs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID], !svcs.isEmpty {
            parts.append("SVC " + svcs.map { $0.uuidString }.joined(separator: ","))
        }
        if let ovl = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID], !ovl.isEmpty {
            parts.append("OVF " + ovl.map { $0.uuidString }.joined(separator: ","))
        }
        if let tx = advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber {
            parts.append("TXP \(tx)")
        }
        let key = name + "|" + parts.joined(separator: " ")
        if let c = advSeen[key] {
            advSeen[key] = c + 1
            return
        }
        advSeen[key] = 1
        let elapsed = String(format: "%.1f", -advStartedAt.timeIntervalSinceNow)
        line("+\(elapsed)s RSSI \(RSSI.stringValue) 「\(name)」")
        for s in parts { line("      " + s) }
    }

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == self.peripheral else { return }
        if let error { line("服务发现错误：\(error.localizedDescription)") }
        services = peripheral.services ?? []
        line("发现 \(services.count) 个服务")
        svcIdx = 0
        chrIdx = 0
        subPhase = 0
        discoveredServices.removeAll()
        writeProbeChar = nil
        writeProbeFinished = false
        notifyCandidates = []
        processCurrentChar()
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral == self.peripheral,
              svcIdx < services.count, service == services[svcIdx] else { return }
        if let error { line("特征发现错误：\(error.localizedDescription)") }
        // 收集候选：可写特征 + 全部可订阅特征（写探测统一用）
        if let chs = service.characteristics {
            for ch in chs { markWriteCandidate(ch) }
        }
        watchdog?.cancel()   // 回调到了，取消单步超时继续流程
        processCurrentChar()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral else { return }
        // 写探测响应：任意被监听的 notify 特征都可能回包
        if writeProbeActive,
           characteristic == notifyChar
              || notifyCandidates.contains(where: { $0.uuid == characteristic.uuid }) {
            if let error {
                line("      ↳ notify 错误：\(error.localizedDescription)")
                return
            }
            guard let v = characteristic.value else { return }
            let key = "CHR " + characteristic.uuid.uuidString + " | " + hex(v)
            writeRespDedup[key, default: 0] += 1
            return
        }
        // notify 收包（枚举订阅窗口）
        if let nc = notifyChar, characteristic == nc {
            if let error {
                line("      ↳ notify 错误：\(error.localizedDescription)")
                return
            }
            guard let v = characteristic.value else { return }
            if writeProbeActive {
                let h = hex(v)
                writeRespDedup[h, default: 0] += 1
            } else {
                notifyCollected.append((data: v, ms: -startedAt.timeIntervalSinceNow * 1000))
            }
            return
        }
        // read 结果
        if let want = pendingReadUUID, characteristic.uuid == want {
            pendingReadUUID = nil
            watchdog?.cancel()
            if let error {
                line("      ↳ 读失败：\(error.localizedDescription)")
            } else if let v = characteristic.value {
                line("      ↳ read[\(v.count)B] " + hex(v))
            }
            // 同特征还有 notify 子步骤 → 订阅；否则下一特征。
            // subPhase==1 说明 watchdog 已先推进到 notify 窗口，晚到的 read 只记值不推进。
            if subPhase == 0 {
                advanceToNotifyOrNext(characteristic)
            }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral, writeProbeActive else { return }
        if let error { line("      ↳ 写确认失败：\(error.localizedDescription)") }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral else { return }
        if let error {
            line("      ↳ 订阅失败（\(characteristic.uuid)）：\(error.localizedDescription)")
        }
    }
}
