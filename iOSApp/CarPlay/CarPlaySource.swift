// SPDX-License-Identifier: GPL-3.0-or-later
// CarPlay 输入源：把 iPhone 的无线 CarPlay 画面接进 NinebotDash 的推流管线。
// RTSP / Bonjour / MFiSAP / Pair-Verify 编排照搬 CarWithin 的 NativeReceiver，
// 但只保留 CarPlay 视频这一条输出：Annex-B 访问单元 → VideoToolbox 解码 → CVPixelBuffer。
import Foundation
import Network
import AVFoundation
import CryptoKit

final class CarPlaySource {
    private let queue = DispatchQueue(label: "NinebotDash.carplay", qos: .userInitiated)
    private let config: CarPlaySourceConfig
    private let identity: AccessoryIdentity
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    private var airPlayIdentity: AirPlayCredentials?
    private var generation = UUID()
    /// SameDeviceProbe 所有方法都跑在主线程（CoreAccessories 传输回调在主队列）。
    private let probe = SameDeviceProbe()
    private var nightMode: Bool?
    /// `_airplay._tcp` 记录是否已真正注册；iOS 16 上必须等它注册后再让 iPhone 收到 0x4301。
    private var airPlayServiceRegistered = false
    private var pendingProbeStart: (() -> Void)?

    // 解码状态（仅 CarPlay 队列访问）
    private var parameters = VideoParameterSets(codec: .h264)
    private var decoder: TailingH264Decoder?
    private var waitingForIDR = true
    private var decodedFrames = 0
    private var keyframeAttempts = 0
    private var lastKeyframeRequestAt: TimeInterval = -.infinity
    private var reportedFirstFrame = false

    /// 所有回调都在 CarPlay 队列上触发（UI 侧自行切主线程）。
    var onLog: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    /// 每解码出一帧调用一次（BGRA CVPixelBuffer）。
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// 8 秒内没有控制连接时回调（主线程）；由 DashboardController 换配件标识重试。
    var onControlWaitTimedOut: ((String) -> Void)?
    /// 0x4301 是否带 Wi-Fi 参数组（config.ssid 非空且本标志为真时才带）。
    var includesWiFiGroup = true

    init(config: CarPlaySourceConfig, identity: AccessoryIdentity) {
        self.config = config
        self.identity = identity
    }

    // MARK: - 生命周期

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            do {
                self.airPlayIdentity = try AirPlayCredentials()
            } catch {
                self.fail("AirPlay 身份创建失败：\(error.localizedDescription)")
                return
            }
            self.log("CarPlay 输入源启动：请求 \(self.config.width)×\(self.config.height) @ \(self.config.maxFPS) FPS \(self.config.videoCodec.displayName)，本机 \(self.config.address)")
            self.listen(port: self.config.port)
        }
    }

    func stop() {
        // 必须强引用 self 直到 stopOnQueue 执行完：DashboardController 调完 stop() 就把
        // carPlaySource 置 nil，弱引用会让 stopOnQueue 根本不跑，旧 NWListener 与 Bonjour
        // 记录一直留着（端口 7000 被占、服务名变成 NinebotDash (2)/(3)…）。
        queue.async { self.stopOnQueue() }
    }

    func requestKeyFrame() {
        queue.async { [weak self] in
            guard let self else { return }
            if let media = self.activeMedia, media.browserScreens?.showingMap == true {
                media.requestMapKeyFrame()
            } else {
                self.sendKeyframeRequest(reason: "外部请求")
            }
        }
    }

    private var activeMedia: CarPlayMediaSession? {
        sessions.values.first(where: { $0.media != nil })?.media
    }

    /// 把完整的多点触点状态（每个被占用槽位一条）作为 HID 触摸报告发给 iPhone。
    /// 调用方负责用 TouchSlots 维护槽位与抬起；这里只做线程切换。
    func sendTouch(_ contacts: [CarPlayInfo.TouchContact]) {
        queue.async { [weak self] in
            guard let self, let media = self.activeMedia else { return }
            media.touch(contacts)
        }
    }

    /// CarPlay 按键（主页/返回/选择/滚轮/媒体键/Siri/接听）→ HID 报告；与 CarWithin 的 pressOnQueue 一致。
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let media = self.activeMedia else {
                self.log("CarPlay 尚未连接，无法发送「\(control.title)」")
                return
            }
            let knobUp = CarPlayInfo.knobReport()
            switch control {
            case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri: media.requestSiri()
            case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            }
        }
    }

    private func stopOnQueue() {
        generation = UUID()
        airPlayServiceRegistered = false
        pendingProbeStart = nil
        listener?.cancel(); listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }
        sessions.removeAll()
        resetDecoderState()
        let stoppedProbe = probe
        DispatchQueue.main.async { stoppedProbe.stop() }
    }

    private func resetDecoderState() {
        decoder?.invalidate()
        decoder = nil
        parameters = VideoParameterSets(codec: .h264)
        waitingForIDR = true
        decodedFrames = 0
        keyframeAttempts = 0
        lastKeyframeRequestAt = -.infinity
        reportedFirstFrame = false
    }

    private func fail(_ message: String) {
        log(message)
        status(message)
        stopOnQueue()
    }

    // MARK: - RTSP 监听（NWListener + Bonjour）

    private func listen(port: UInt16?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: config.audioEnabled)
                let txt: [String: String] = [
                    "deviceid": config.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier,
                    "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
                ]
                candidate.service = NWListener.Service(name: config.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self, weak candidate] change in
                    guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                    self.log("Bonjour 注册状态：\(change)")
                    // iOS 16：_airplay._tcp 记录可被解析之前发出的 0x4301 不会被回连。
                    guard String(describing: change).lowercased().hasPrefix("add") else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation else { return }
                        self.airPlayServiceRegistered = true
                        if let pending = self.pendingProbeStart {
                            self.pendingProbeStart = nil
                            self.log("AirPlay Bonjour 服务已注册，现在创建 iAP2 配件端点")
                            pending()
                        } else {
                            self.probe.bonjourDidRegister()
                        }
                    }
                }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail("监听器未获得端口"); return }
                    self.log("原生 RTSP 监听器已在端口 \(actualPort) 就绪")
                    self.status("等待 iPhone 发起 CarPlay 会话…")
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation else { return }
                        var live = self.config
                        live.port = actualPort
                        self.probe.onLog = { [weak self] message in self?.log(message) }
                        self.probe.onStage = { [weak self] message in self?.status(message) }
                        self.probe.onFinished = { [weak self] message in
                            self?.log("本机配件会话结束：\(message)")
                            self?.status(message)
                        }
                        self.probe.onControlWaitTimedOut = { [weak self] message in
                            guard let self else { return }
                            if let handler = self.onControlWaitTimedOut { handler(message) }
                            else { self.log(message); self.status(message) }
                        }
                        let beginAccessory = { [weak self] in
                            guard let self, self.generation == generation else { return }
                            self.probe.firstSendIncludesWiFi = self.includesWiFiGroup && !live.ssid.isEmpty
                            self.probe.start(configuration: live, identity: self.identity)
                            if self.airPlayServiceRegistered { self.probe.bonjourDidRegister() }
                        }
                        if self.airPlayServiceRegistered {
                            beginAccessory()
                        } else {
                            self.pendingProbeStart = beginAccessory
                            self.log("等待 _airplay._tcp Bonjour 注册完成，暂不启动 iAP2")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                                guard let self, let pending = self.pendingProbeStart else { return }
                                self.pendingProbeStart = nil
                                self.log("Bonjour 等待超过 3 秒，先启动 iAP2；0x4301 由 SameDeviceProbe 的 1.5 秒兜底保护")
                                pending()
                            }
                        }
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log("端口 \(port!) 已被占用，正在申请可用端口")
                        candidate.cancel(); self.listener = nil
                        self.listen(port: nil)
                    } else {
                        self.fail("监听器失败：\(error.localizedDescription)")
                    }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                self.log("RTSP TCP 已被监听器接受：远端 \(connection.endpoint)")
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log("收到控制连接")
                        let run = self.generation
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == run else { return }
                            self.probe.didConnectControl()
                        }
                        self.receive(connection, id: id, state: state)
                    case .waiting(let error):
                        self.log("RTSP TCP 连接等待网络条件（远端 \(state.peerAddress)）：\(error.localizedDescription)")
                    case .failed(let error):
                        self.log("控制连接 TCP 失败（\(state.peerAddress)）：\(error.localizedDescription)")
                        state.media?.stop()
                        self.sessions.removeValue(forKey: id)
                        self.connections.removeValue(forKey: id)
                    case .cancelled:
                        self.log("控制连接 TCP 已关闭（\(state.peerAddress)）")
                        state.media?.stop()
                        self.sessions.removeValue(forKey: id)
                        self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log("端口 \(port!) 已被占用，正在申请可用端口")
                listen(port: nil)
            } else { fail("无法创建监听器：\(error.localizedDescription)") }
        } catch { fail("无法创建监听器：\(error)") }
    }

    // MARK: - 控制通道

    private final class SessionState {
        let verifiedStreams = CarPlayMediaSession.VerifiedMediaStreams()
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }

    private func receive(_ connection: NWConnection, id: UUID, state: SessionState) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        self.log("\(request.method) \(request.target.prefix(100)) [\(request.body.count) 字节]")
                        let response = try self.respond(request, state: state)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error {
                                self?.log("控制通道写入失败：\(error.localizedDescription)")
                                connection.cancel()
                            }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log("Pair-Verify 已通过，已启用加密控制")
                            let run = self.generation
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.generation == run else { return }
                                self.probe.didVerifyControl()
                            }
                        }
                    }
                }
                if complete || error != nil {
                    connection.cancel()
                    state.media?.stop()
                    self.sessions.removeValue(forKey: id)
                    self.connections.removeValue(forKey: id)
                } else {
                    self.receive(connection, id: id, state: state)
                }
            } catch {
                self.log("控制连接被拒绝：\(error)")
                connection.cancel()
                state.media?.stop()
                self.sessions.removeValue(forKey: id)
                self.connections.removeValue(forKey: id)
            }
        }
    }

    private func respond(_ request: RTSPRequest, state: SessionState) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _):
            return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed("在配件会话通过验证前收到 SETUP")
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: config.audioEnabled, hevc: config.videoCodec == .h265,
                                                verifiedStreams: nil,
                                                tracksOpeningPicture: true,
                                                useUptimeClock: config.usesLocalIOS16Compatibility)
                media.onLog = { [weak self] in self?.log($0) }
                media.onStartupMilestone = { [weak self] milestone in
                    guard let self else { return }
                    let run = self.generation
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == run else { return }
                        self.probe.noteStartupMilestone(milestone)
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                media.onVideo = { [weak self, weak media] data, codec in
                    guard let self, let media, self.activeMedia === media else { return }
                    self.handleVideo(data, codec: codec)
                }
                state.media = media
            }
            do {
                return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
            } catch let refusal as CarPlayMediaSession.VerifiedMediaStreams.Refusal {
                log(refusal == .reusedID ? "CarPlay screen: retired stream ID; a fresh video SETUP is required"
                                         : "CarPlay screen: stream ID history full; a new verified control session is required")
                return RTSPResponse(status: 455, reason: "Method Not Valid in This State")
            }
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed("在 SETUP 前收到 RECORD") }
            log("已接受 CarPlay RECORD，正在等待视频")
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed("pair-setup 不可用") }
            let body = try setup.handle(request.body)
            if setup.complete { log("Pair-Setup 已完成，已保存通过验证的控制端") }
            // iOS 16.5+ 的 AirPlay/HAP 配对应答按 octet-stream 发送；pairing+tlv8 会被系统提前断开。
            return RTSPResponse(body: body, contentType: "application/octet-stream")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed("pair-verify 不可用") }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/octet-stream")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(config)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log("已生成 MFiSAP 响应，正在等待 iPhone 接受")
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed("验证完成前收到 command") }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? "未知"
                log("CarPlay 命令：\(type)")
            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN：媒体会话已全部停止")
            }
            return RTSPResponse()
        default:
            log("尚未实现：\(request.method) \(request.target.prefix(80))")
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }

    // MARK: - 视频解码

    private func handleVideo(_ data: Data, codec: VideoCodec) {
        do {
            let units = try AnnexB.units(in: data)
            var picture: [Data] = []
            for unit in units {
                if codec.parameterSet(unit) != nil {
                    if parameters.absorb(unit) { waitingForIDR = true }
                } else {
                    picture.append(unit)
                }
            }
            let keyframe = units.contains { codec.isRandomAccess($0) }
            if waitingForIDR {
                guard parameters.isComplete, keyframe, !picture.isEmpty else {
                    requestKeyframeIfNeeded(reason: "等待关键帧")
                    return
                }
                decoder?.invalidate()
                decoder = try TailingH264Decoder(
                    configuration: parameters.decoderConfigurationRecord(),
                    output: { [weak self] image in self?.emit(image) },
                    failure: { [weak self] error in self?.log("CarPlay 解码失败：\(error.localizedDescription)") }
                )
                waitingForIDR = false
            }
            guard let decoder, !picture.isEmpty else { return }
            try decoder.decode(AnnexB.lengthPrefixed(picture),
                               presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                               isKeyframe: keyframe)
            decoder.waitForFrames()
        } catch {
            decoder?.invalidate()
            decoder = nil
            waitingForIDR = true
            log("CarPlay 解码错误：\(error)")
            requestKeyframeIfNeeded(reason: "解码恢复")
        }
    }

    private func emit(_ image: CVPixelBuffer) {
        // VideoToolbox 在内部线程回调，这里只做线程安全的交付；
        // 其余状态（首帧日志/状态/探测）切回 CarPlay 队列，避免与 handleVideo 竞争。
        onFrame?(image)
        queue.async { [weak self] in
            guard let self, !self.reportedFirstFrame else { return }
            self.reportedFirstFrame = true
            self.decodedFrames += 1
            self.keyframeAttempts = 0
            self.log("CarPlay 首帧已解码（\(CVPixelBufferGetWidth(image))×\(CVPixelBufferGetHeight(image))）")
            self.status("CarPlay 画面已就绪")
            let run = self.generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == run else { return }
                self.probe.didReceiveVideo()
            }
        }
    }

    private func requestKeyframeIfNeeded(reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastKeyframeRequestAt >= 1.0 else { return }
        lastKeyframeRequestAt = now
        keyframeAttempts += 1
        guard keyframeAttempts <= 12 else { return }
        sendKeyframeRequest(reason: reason)
        // 1 秒后仍没有关键帧就再要一次（iPhone 只在事件通道上响应 forceKeyFrame）。
        let run = generation
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.generation == run, self.waitingForIDR else { return }
            self.requestKeyframeIfNeeded(reason: reason)
        }
    }

    private func sendKeyframeRequest(reason: String) {
        let sent = activeMedia?.requestKeyFrame() ?? false
        log("\(reason)：请求关键帧（第 \(keyframeAttempts) 次，\(sent ? "已发送" : "事件通道未就绪")）")
    }

    private func log(_ message: String) { onLog?(message) }
    private func status(_ message: String) { onStatus?(message) }
}
