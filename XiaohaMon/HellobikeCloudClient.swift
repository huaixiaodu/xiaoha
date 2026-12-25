// HellobikeCloudClient.swift
// XiaohaMon - 小哈电量助手
//
// 哈啰换电云端兜底数据源：BLE（小哈广播 / BMS 直连）不可用时，从
// switchpowerapi.hellobike.com 拉取电池云端镜像数据（SOC / 电压 / 电流 /
// 单体电压 / 温度 / 租赁规格）。接口为明文 JSON POST，无需加密签名。
//
// 接口协议参考社区 Scriptable 组件的抓包结果：
//   POST https://switchpowerapi.hellobike.com/api?action=<action>
//   Headers: Content-Type: text/plain;charset=UTF-8, systemCode: 63,
//            Origin/Referer: https://m.hellobike.com, 哈啰 App UA
//   Body:    {systemCode:"61", version, appVersion, action, token, ticket,
//             chaosChangeBattery:true, os:"iOS", appName:"AppHelloPowerAliMP", ...}
//   Resp:    {code:0,...}；code==103 表示 token/ticket 失效
//
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

// MARK: - 配置与状态

/// 云端兜底数据源的用户配置（UserDefaults 持久化）。
public struct HellobikeCloudConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var token: String
    public var ticket: String
    public var batteryNo: String
    public var cityCode: String
    public var adCode: String
    /// 云端数据超过该分钟数（按 BMS 上报时间 reportTime 计）即视为过期。
    public var staleMinutes: Double

    public init(
        enabled: Bool = false,
        token: String = "",
        ticket: String = "",
        batteryNo: String = "",
        cityCode: String = "010",
        adCode: String = "",
        staleMinutes: Double = 25.0
    ) {
        self.enabled = enabled
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ticket = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        self.batteryNo = batteryNo.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cityCode = cityCode.trimmingCharacters(in: .whitespacesAndNewlines)
        self.adCode = adCode.trimmingCharacters(in: .whitespacesAndNewlines)
        self.staleMinutes = min(max(staleMinutes, 3.0), 240.0)
    }

    /// 四项凭据齐全才允许请求。
    public var isReady: Bool {
        !token.isEmpty && !ticket.isEmpty && !batteryNo.isEmpty && enabled
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, token, ticket, batteryNo, cityCode, adCode, staleMinutes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            token: try c.decodeIfPresent(String.self, forKey: .token) ?? "",
            ticket: try c.decodeIfPresent(String.self, forKey: .ticket) ?? "",
            batteryNo: try c.decodeIfPresent(String.self, forKey: .batteryNo) ?? "",
            cityCode: try c.decodeIfPresent(String.self, forKey: .cityCode) ?? "010",
            adCode: try c.decodeIfPresent(String.self, forKey: .adCode) ?? "",
            staleMinutes: try c.decodeIfPresent(Double.self, forKey: .staleMinutes) ?? 25.0
        )
    }
}

/// 一次云端拉取的解析结果。
public struct HellobikeCloudState: Codable, Equatable, Sendable {
    /// 电池 SOC（0-100），来自 getBatteryLifeInfo 的 hidedBatteryLife ?? batteryLife。
    public var percent: Int?
    /// 电池 BMS 数据上报时间（云端镜像时间戳，毫秒转 Date）。
    public var reportTime: Date?
    public var fetchedAt: Date

    // —— BMS 实时镜像（sell.batteryInfo.status）——
    public var voltageV: Double?
    public var currentA: Double?
    public var cellMaxV: Double?
    public var cellMinV: Double?
    public var tempsC: [Double]
    public var mosTempC: Double?
    public var envTempC: Double?

    // —— 规格 / 容量口径 ——
    public var skuVolt: Double?      // 租赁规格 "48V/50Ah" 的 48
    public var skuAh: Double?        // 租赁规格 50
    public var nameplateAh: Double?  // BMS 铭牌标称容量
    public var nameplateModel: String?
    public var capacityAh: Double?   // 生效容量口径
    public var remainAh: Double?     // 剩余容量 = pct × capacity
    public var healthLevel: Int?

    /// 哈啰拒绝实时数据接口（sell.* code 100 无权限——仅对商家/运维身份开放）。
    /// 此时 voltage/current/单体/温度/铭牌永远拿不到，App 只能显示电量与租赁规格。
    public var bmsAccessDenied: Bool

    public var lastError: String?

    public init() {
        self.fetchedAt = Date()
        self.tempsC = []
        self.bmsAccessDenied = false
    }

    /// 云端数据的真实龄期（以电池上报时间为准，而非本地拉取时间）。
    public func dataAge(now: Date = Date()) -> TimeInterval? {
        reportTime.map { max(0, now.timeIntervalSince($0)) }
    }

    /// 数据是否仍在有效期（reportTime 未过期且电量存在）。
    public func isFresh(config: HellobikeCloudConfig, now: Date = Date()) -> Bool {
        guard percent != nil else { return false }
        guard let age = dataAge(now: now) else {
            // 无上报时间时退回按本地拉取时间判定
            return now.timeIntervalSince(fetchedAt) <= config.staleMinutes * 60
        }
        return age <= config.staleMinutes * 60
    }
}

// MARK: - 云端客户端

/// 哈啰换电云端接口客户端。`fetch()` 在后台 Task 中调用，返回解析后的状态。
public final class HellobikeCloudClient: @unchecked Sendable {

    public static let shared = HellobikeCloudClient()

    private static let base = "https://switchpowerapi.hellobike.com/api"
    private static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6_1 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148; app=easybike; "
        + "version=7.0.53; webContainer=realm_3.0.0"

    private let session: URLSession

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpAdditionalHeaders = [
            "User-Agent": Self.ua,
            "Origin": "https://m.hellobike.com",
            "Referer": "https://m.hellobike.com/"
        ]
        // 小组件脚本用 text/plain 绕过 CORS 预检；App 内直接用 JSON 也被服务端接受，
        // 保持一致降低风控差异。
        cfg.httpAdditionalHeaders?["Content-Type"] = "text/plain;charset=UTF-8"
        self.session = URLSession(configuration: cfg)
    }

    // MARK: 错误

    public enum CloudError: LocalizedError {
        case credentialExpired   // code 103：token/ticket 失效
        case apiCode(Int, String)
        case badResponse

        public var errorDescription: String? {
            switch self {
            case .credentialExpired:
                return "凭据失效(code 103)：请重新抓包哈啰 App 更新 token/ticket"
            case .apiCode(let code, let msg):
                return "云端接口 code=\(code) \(msg)"
            case .badResponse:
                return "云端响应解析失败"
            }
        }
    }

    // MARK: 主入口

    /// sell.* 实时数据接口的权限拒绝记忆（App 会话级）：普通租赁用户 token
    /// 对这些接口一律返回 code 100「无权限操作」（2025-12 实测，与参数无关）。
    /// 记忆后不再重复请求，避免每轮兜底白打两个被拒的请求。
    private static var deniedActions: Set<String> = []

    /// 并行请求 4 个接口：getBatteryLifeInfo（必须成功）+ BMS 实时 + 租赁规格 + BMS 铭牌。
    public func fetch(config: HellobikeCloudConfig) async throws -> HellobikeCloudState {
        guard config.isReady else {
            throw CloudError.apiCode(-1, "云端兜底未配置完整（token/ticket/电池编号）")
        }
        let bn = config.batteryNo

        async let lifeTask = call(
            "switchpower.user.getBatteryLifeInfo",
            extra: [
                "waitBatteryLifeCmdResultFlag": true,
                "cityCode": config.cityCode,
                "batteries": [["batteryNo": bn]]
            ],
            config: config
        )
        async let skuTask = call(
            "switchpower.user.getReceiveBatteryInfoV3",
            extra: ["cityCode": config.cityCode, "adCode": config.adCode],
            config: config
        )

        let life = try await lifeTask
        let sku = try? await skuTask
        let bms = await callOptional(
            "switchpower.sell.batteryInfo.status",
            deniedKey: "bms",
            extra: ["batteries": [["batteryNo": bn]], "batteryNo": bn],
            config: config
        )
        let plate = await callOptional(
            "switchpower.sell.bms.param.config",
            deniedKey: "plate",
            extra: ["batteries": [["batteryNo": bn]], "batteryNo": bn],
            config: config
        )

        var state = HellobikeCloudState()
        state.fetchedAt = Date()
        state.bmsAccessDenied = Self.deniedActions.contains("bms") || Self.deniedActions.contains("plate")

        // 1) 电量 + 上报时间
        let bind = (life["data"] as? [String: Any])?["bindBatteries"]
            .flatMap { $0 as? [[String: Any]] }?.first ?? [:]
        let pct = Self.num(bind["hidedBatteryLife"]) ?? Self.num(bind["batteryLife"])
        state.percent = pct.map { min(max(Int($0.rounded()), 0), 100) }
        if let ms = Self.num(bind["reportTime"]), ms > 0 {
            state.reportTime = Date(timeIntervalSince1970: ms / 1000.0)
        }
        state.healthLevel = Self.num(bind["level"]).map { Int($0) }
        guard state.percent != nil else {
            throw CloudError.badResponse
        }

        // 2) BMS 实时镜像（电压/电流/单体/温度）
        if let bmsDict = bms?["data"] as? [String: Any] {
            state.voltageV = Self.num(bmsDict["voltage"])
            state.currentA = Self.num(bmsDict["current"])
            state.cellMaxV = Self.numLoose(bmsDict["cellMaxVoltage"])   // 可能是 "3.654/V"
            state.cellMinV = Self.numLoose(bmsDict["cellMinVoltage"])
            var temps: [Double] = []
            for key in ["batteryTemperatureOne", "batteryTemperatureTwo",
                        "batteryTemperatureThree", "batteryTemperatureFour"] {
                if let t = Self.num(bmsDict[key]) { temps.append(t) }
            }
            state.tempsC = temps
            state.mosTempC = Self.num(bmsDict["mosTemperature"])
            state.envTempC = Self.num(bmsDict["envTemperature"])
        }

        // 3) 租赁规格 "48V/50Ah"
        if let skuDict = sku?["data"] as? [String: Any] {
            for item in Self.array(skuDict["batteryList"]) {
                guard let no = Self.str(item["batteryNo"]), no == bn else { continue }
                if let type = Self.str(item["batteryType"]) {
                    // 宽松匹配：48V/50Ah、48V50AH 等
                    let ns = type as NSString
                    let re = try? NSRegularExpression(pattern: "([0-9]+(?:\\.[0-9]+)?)\\s*V\\s*/\\s*([0-9]+(?:\\.[0-9]+)?)\\s*Ah",
                                                      options: [.caseInsensitive])
                    if let m = re?.firstMatch(in: type, range: NSRange(location: 0, length: ns.length)) {
                        state.skuVolt = Double(ns.substring(with: m.range(at: 1)))
                        state.skuAh = Double(ns.substring(with: m.range(at: 2)))
                    }
                }
                break
            }
        }

        // 4) BMS 铭牌参数（标称容量 / 电池型号）
        if let plateDict = plate?["data"] as? [String: Any] {
            for p in Self.array(plateDict["parameterList"]) {
                let name = Self.str(p["parameteryName"]) ?? ""
                let val = Self.str(p["parameteryValue"]) ?? ""
                if name.contains("标称容量") {
                    let digits = val.filter { $0.isNumber || $0 == "." }
                    if let v = Double(digits), v > 0 { state.nameplateAh = v }
                } else if name.contains("电池型号") {
                    state.nameplateModel = val
                }
            }
        }

        // 容量口径：租赁规格优先（与小组件默认 sku 口径一致），铭牌兜底
        state.capacityAh = state.skuAh ?? state.nameplateAh
        if let cap = state.capacityAh, let pct = state.percent {
            state.remainAh = (Double(pct) / 100.0 * cap * 10).rounded() / 10
        }
        return state
    }

    // MARK: 请求层

    /// 失败可容忍的调用：code 100（无权限）记入 deniedActions 不再重试；其余错误静默吞掉。
    private func callOptional(_ action: String, deniedKey: String,
                              extra: [String: Any], config: HellobikeCloudConfig) async -> [String: Any]? {
        guard !Self.deniedActions.contains(deniedKey) else { return nil }
        do {
            return try await call(action, extra: extra, config: config)
        } catch CloudError.apiCode(let code, _) where code == 100 {
            Self.deniedActions.insert(deniedKey)
            return nil
        } catch {
            return nil
        }
    }

    private func call(_ action: String, extra: [String: Any], config: HellobikeCloudConfig) async throws -> [String: Any] {
        var body: [String: Any] = [
            "systemCode": "61",
            "version": "6.40.10",
            "appVersion": "7.0.53",
            "action": action,
            "token": config.token,
            "ticket": config.ticket,
            "chaosChangeBattery": true,
            "os": "iOS",
            "appName": "AppHelloPowerAliMP"
        ]
        for (k, v) in extra { body[k] = v }

        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            throw CloudError.badResponse
        }
        var req = URLRequest(url: URL(string: Self.base + "?" + action)!)
        req.httpMethod = "POST"
        req.httpBody = payload
        req.setValue("63", forHTTPHeaderField: "systemCode")
        req.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw CloudError.badResponse
        }
        guard let root = try? JSONSerialization.jsonObject(with: data), let json = root as? [String: Any] else {
            throw CloudError.badResponse
        }
        let code = Self.num(json["code"]) ?? -1
        if code == 103 { throw CloudError.credentialExpired }
        guard code == 0 else {
            throw CloudError.apiCode(Int(code), Self.str(json["msg"]) ?? "")
        }
        return json
    }

    // MARK: 类型宽松解析（哈啰接口字段在字符串/数字间漂移）

    static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d.isFinite ? d : nil }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// "3.654/V" → 3.654（截掉单位后缀再取数字）
    static func numLoose(_ v: Any?) -> Double? {
        guard let s = v as? String else { return num(v) }
        let digits = s.prefix { $0.isNumber || $0 == "." }
        return Double(digits)
    }

    static func str(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    static func array(_ v: Any?) -> [[String: Any]] {
        (v as? [[String: Any]]) ?? []
    }
}

// MARK: - 兜底仲裁

/// App 级二次仲裁：把 vendor resolver 的结果与云端兜底合并。
///
/// 规则（BLE 实时数据永远优先于云端；云端优先于估算/无数据）：
/// 1. base 无数据（percent == nil）且云端新鲜 → 云端接管
/// 2. base 是电压估算级（voltageEstimated，精度最低）且云端新鲜 → 云端接管
/// 3. base 是小哈广播：比龄期 —— 云端 reportTime 比广播样本新（且广播龄期 > 90s）
///    时云端接管；否则保持广播读数
/// 4. base 是 BMS 直连 / 车机 BLE（秒级实时）→ 永远保持
public enum CloudFallbackArbiter {

    public static func apply(
        base: ResolvedBatteryState,
        cloud: HellobikeCloudState?,
        config: HellobikeCloudConfig,
        now: Date = Date()
    ) -> ResolvedBatteryState {
        guard config.enabled, let cloud, cloud.isFresh(config: config, now: now) else {
            return base
        }

        let cloudAge = cloud.dataAge(now: now)
        switch base.sourceKind {
        case .smartBMS, .vehicleBLE, .hellobikeCloud:
            // 直连实时数据（或已是云端）永不覆盖
            return base
        case .xiaohaBLE:
            // 广播与云端都是电池上报：谁更新用谁。
            // 广播 4s 扫描窗内龄期通常 < 数十秒；云端上报周期分钟级。
            if let bAge = base.xiaohaAgeSec, let cAge = cloudAge, cAge + 90 < bAge {
                return cloudResolved(cloud: cloud, batteryNo: config.batteryNo, now: now)
            }
            return base
        case .none, .demo, .voltageEstimated:
            return cloudResolved(cloud: cloud, batteryNo: config.batteryNo, now: now)
        }
    }

    /// 用云端数据构造最终展示状态（电压/电流一并带上）。
    private static func cloudResolved(
        cloud: HellobikeCloudState, batteryNo: String, now: Date
    ) -> ResolvedBatteryState {
        var out = ResolvedBatteryState()
        out.percent = cloud.percent
        out.sourceKind = .hellobikeCloud
        out.voltageVolts = cloud.voltageV
        out.bmsCurrentAmps = cloud.currentA
        out.isEstimated = false
        out.bmsDeviceName = batteryNo.isEmpty ? "哈啰云端" : "电池 \(batteryNo)"
        out.xiaohaAgeSec = cloud.dataAge(now: now).map { $0.rounded() }
        // 单体压差供仪表展示
        if let mx = cloud.cellMaxV, let mn = cloud.cellMinV {
            out.bmsDeltaCellMv = Int(((mx - mn) * 1000).rounded())
        }
        return out
    }
}
