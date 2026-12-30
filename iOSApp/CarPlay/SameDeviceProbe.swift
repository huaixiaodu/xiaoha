import Foundation
import UIKit

/// Main-queue session for the direct accessory transport.
///
/// iOS 16 兼容要点（移植自 CarWithin iOS 16.5 修复分支）：
/// - 0x4301 必须排在 `_airplay._tcp` Bonjour 通告之后，否则 iPhone 收下请求却从不回连控制 TCP；
/// - 8 秒内没有控制连接时回调上层换配件标识重试，而不是反复发同一份 0x4301 干等 45 秒；
/// - 45 秒兜底计时保留，作为最后一道超时提示。
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: CarPlaySourceConfig?
    private var messageBytes = Data()
    private var requested = false
    private var controlConnected = false
    private var milestone: CarPlayMediaSession.StartupMilestone?
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true
    private var restartedAfterHandoff = false

    // Bonjour 就绪门控与 0x4301 重试状态
    private var bonjourReady = false
    private var bonjourAt: TimeInterval?
    private var pendingStart: CarPlaySourceConfig?
    private var resentAfterBonjour = false
    private var fallbackScheduled = false
    private var delayScheduled = false
    /// Bonjour 注册完成后等待多久再发 0x4301（给 iOS 的 mDNS 缓存一点稳定时间）。
    var startDelay: TimeInterval = 0.3
    /// 首次 0x4301 是否带 Wi-Fi 参数组（NinebotDash 没有 SSID 采集，默认省略）。
    var firstSendIncludesWiFi = false
    /// 发出 0x4301 后等控制连接的时间；超时交给上层换标识重试。
    var controlWait: TimeInterval = 8

    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    /// 8 秒内没有控制连接时触发；未设置时按超时结束本次探测。
    var onControlWaitTimedOut: ((String) -> Void)?

    func start(configuration: CarPlaySourceConfig, identity: AccessoryIdentity, expectsLocalControl: Bool = true,
               restartedAfterHandoff: Bool = false) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        self.restartedAfterHandoff = restartedAfterHandoff
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested, !self.controlVerified else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if self.receivedVideo { return }
                if !self.requested && !self.controlVerified {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                } else if self.expectsLocalControl && !self.controlVerified {
                    if configuration.usesLocalIOS16Compatibility && self.milestone == nil {
                        self.finish(CWL("已请求启动 CarPlay，45 秒内未收到控制连接。请检查 Wi-Fi 后重试。"))
                    } else {
                        self.finish(CWL("CarPlay 控制连接尚未通过验证，请检查 Wi-Fi 后重试。"))
                    }
                } else if self.expectsLocalControl {
                    if #available(iOS 17, *) { return }
                    switch self.milestone {
                    case .record:
                        self.finish(CWL("CarPlay 已开始会话，但 45 秒内未请求视频流。"))
                    case .screenSetup:
                        self.finish(CWL("CarPlay 已请求视频流，但 45 秒内未连接视频通道。"))
                    case .videoTCP:
                        self.finish(CWL("CarPlay 视频通道已连接，但 45 秒内未收到首个关键帧。"))
                    default:
                        self.finish(CWL("CarPlay 控制连接已通过验证，但 45 秒内未收到首帧。"))
                    }
                }
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlVerified = false; receivedVideo = false
        controlConnected = false
        milestone = nil
        bonjourReady = false; bonjourAt = nil; pendingStart = nil
        resentAfterBonjour = false; fallbackScheduled = false; delayScheduled = false
    }
    func noteStartupMilestone(_ next: CarPlayMediaSession.StartupMilestone) {
        guard active, expectsLocalControl, !receivedVideo,
              next.rawValue > (milestone?.rawValue ?? -1) else { return }
        milestone = next
    }
    /// TCP 控制连接已建立（AirPlay RTSP 端口收到回连）。
    func didConnectControl() {
        guard active, !controlConnected else { return }
        controlConnected = true
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }
    func didVerifyControl() {
        guard active, !controlVerified else { return }
        controlVerified = true
        controlConnected = true
        stage(CWL("CarPlay 控制连接已验证，等待视频"))
    }
    func didReceiveVideo() {
        guard active else { return }
        receivedVideo = true
    }

    /// 由接收端在 `_airplay._tcp` Bonjour 记录真正注册完成后调用（主线程）。
    func bonjourDidRegister() {
        if bonjourAt == nil { bonjourAt = ProcessInfo.processInfo.systemUptime }
        bonjourReady = true
        guard active, !controlConnected else { return }
        if let pendingStart {
            attemptStart(pendingStart, generation: generation)
        } else if requested, !resentAfterBonjour, let configuration {
            // 极端情况下 0x4301 先发了出去：通告完成后再补发一次。
            resentAfterBonjour = true
            onLog?(CWL("AirPlay 服务通告完成，补发一次 0x4301"))
            do { try requestSession(configuration, includeWiFi: firstSendIncludesWiFi) }
            catch { onLog?(CWL("补发 0x4301 失败：{1}", [String(describing: error)])) }
        }
    }

    private func attemptStart(_ configuration: CarPlaySourceConfig, generation run: UUID) {
        guard active, generation == run, !controlConnected else { return }
        guard bonjourReady, let registeredAt = bonjourAt else {
            onLog?(CWL("CarPlay 已可用，但 AirPlay Bonjour 尚未就绪，暂缓 0x4301"))
            scheduleFallback(generation: run)
            return
        }
        let wait = registeredAt + max(0, startDelay) - ProcessInfo.processInfo.systemUptime
        if wait > 0.05 {
            guard !delayScheduled else { return }
            delayScheduled = true
            onLog?(CWL("等待 AirPlay 通告稳定后发送 0x4301，还需 {1} 毫秒", [String(Int(wait * 1000))]))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.delayScheduled = false
                self.attemptStart(configuration, generation: run)
            }
            return
        }
        beginStart(configuration, generation: run)
    }

    /// Bonjour 通告迟迟不来时不无限等待：1.5 秒后按原样发送 0x4301。
    private func scheduleFallback(generation run: UUID) {
        guard !fallbackScheduled else { return }
        fallbackScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.active, self.generation == run, !self.controlConnected else { return }
            if !self.bonjourReady {
                self.onLog?(CWL("等待 AirPlay 通告超时，按原样回复 0x4301"))
                self.bonjourAt = ProcessInfo.processInfo.systemUptime - self.startDelay
                self.bonjourReady = true
            }
            if let pending = self.pendingStart { self.attemptStart(pending, generation: run) }
        }
    }

    private func beginStart(_ configuration: CarPlaySourceConfig, generation run: UUID) {
        guard active, generation == run, !controlConnected, !requested else { return }
        pendingStart = nil
        if configuration.suppressSessionRequest {
            // 排障模式：不发 0x4301，iPhone 不会回连；让 20/45 秒兜底计时自然结束本次会话。
            onLog?(CWL("排障模式：已跳过 0x4301 会话请求，仅保留 AirPlay 通告与 RTSP 监听"))
            return
        }
        do {
            try requestSession(configuration, includeWiFi: firstSendIncludesWiFi)
        } catch {
            finish(CWL("会话请求失败：{1}", [String(describing: error.localizedDescription)]))
            return
        }
        requested = true
        stage(CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: configuration.address), String(describing: configuration.port)]))
        guard expectsLocalControl else { return }
        let wait = controlWait
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.active, self.generation == run, self.requested, !self.controlConnected else { return }
            let message = CWL("iOS 未发起 CarPlay 控制连接（已等 {1} 秒）", [String(describing: Int(wait))])
            if let callback = self.onControlWaitTimedOut { callback(message) }
            else { self.finish(message) }
        }
        for delay in [3.0, 7.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                let addresses = CarPlaySourceConfig.localIPv4Addresses()
                self.onLog?(CWL("已等 {1} 秒仍无控制连接；本机 IPv4：{2}",
                    [String(format: "%.1f", delay), addresses.isEmpty ? CWL("无") : addresses.joined(separator: "、")]))
            }
        }
    }

    private func requestSession(_ configuration: CarPlaySourceConfig, includeWiFi: Bool = true) throws {
        // 免配置仪表流程（九号等）中 SSID 可为空：仪表自身就是热点，不需要 Wi-Fi 组。
        // 空名称会触发 AccessoryMessages.WiFi 的 malformed 校验，直接终止会话；
        // 省略 Wi-Fi 组与 CarLink 握手路径（includeWiFi: false）语义一致。
        let wifi = includeWiFi && !configuration.ssid.isEmpty
            ? try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
            : nil
        onLog?(CWL("0x4301 参数：地址 {1}:{2}，设备 {3}，名称「{4}」，Wi-Fi 组 {5}，SSID {6} 字符，密码 {7} 字符，信道 {8}",
            [String(describing: configuration.address), String(describing: configuration.port), String(describing: configuration.deviceID),
             String(describing: configuration.name), String(describing: wifi == nil ? CWL("省略") : CWL("发送")),
             String(configuration.ssid.utf8.count), String(configuration.password.utf8.count), String(describing: configuration.wifiChannel)]))
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }
    private func retryAfterNetworkHandoff(_ configuration: CarPlaySourceConfig, includeWiFi: Bool) {
        let run = generation
        let alreadyRestarted = restartedAfterHandoff
        for delay in (alreadyRestarted ? [2.0, 5.0, 9.0] : [2.0, 5.0]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run, self.milestone == nil,
                      !self.controlVerified, !self.receivedVideo,
                      CarPlaySourceConfig.wifiIPv4Address() == configuration.address else { return }
                do { try self.requestSession(configuration, includeWiFi: includeWiFi) }
                catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error.localizedDescription)])) }
            }
        }
        guard !alreadyRestarted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.active, self.generation == run, self.milestone == nil,
                  UIApplication.shared.applicationState == .active, !self.controlVerified, !self.receivedVideo, let identity = self.identity,
                  CarPlaySourceConfig.wifiIPv4Address() == configuration.address else { return }
            self.onLog?("Wi-Fi 切换后仍未收到本机控制连接，保留接收端，重建本机 CarPlay 配件端点。")
            self.start(configuration: configuration, identity: identity, restartedAfterHandoff: true)
        }
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if controlConnected || controlVerified || (!expectsLocalControl && requested) { return }
            if configuration.carLinkVehiclePort != nil {
                // BLE handoff already joined this network. Keep the current association.
                guard !requested, CarPlaySourceConfig.wifiIPv4Address() == configuration.address else { return }
                try requestSession(configuration, includeWiFi: false)
                requested = true
                stage("已沿用当前车机 Wi-Fi 请求启动本机 CarPlay，正在等待控制连接。")
                retryAfterNetworkHandoff(configuration, includeWiFi: false)
                return
            }
            if configuration.retriesLocalSourceAfterWiFiChange, requested { return }
            guard !requested, pendingStart == nil else { return }
            pendingStart = configuration
            attemptStart(configuration, generation: generation)
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}
