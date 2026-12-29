// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// 哈啰换电（小哈锂电）云端电量配置。
/// token / ticket 与哈啰 App 抓包（Scriptable 脚本同款）一致，过期后接口返回 code=103。
public struct XiaohaCloudConfig: Codable, Sendable, Equatable {
    /// 默认值取自用户提供的「哈啰电量_更新.scriptable」配置区，可在设置页修改。
    public static let defaultToken = "aa7174058c6c40ab84e28043f0c93280"
    public static let defaultTicket = "MTc5NzI0OTk3OA==.WXTJiUYyDQh7tB53/K7Rq/IOlbG1MqPvwgw/6PKMa2c="
    public static let defaultBatteryNo = "8905088038"
    public static let defaultCityCode = "010"
    public static let defaultAdCode = "110113"

    public var enabled: Bool
    public var token: String
    public var ticket: String
    public var batteryNo: String
    public var cityCode: String
    public var adCode: String
    public var pollIntervalSec: Double

    public init(
        enabled: Bool = true,
        token: String = XiaohaCloudConfig.defaultToken,
        ticket: String = XiaohaCloudConfig.defaultTicket,
        batteryNo: String = XiaohaCloudConfig.defaultBatteryNo,
        cityCode: String = XiaohaCloudConfig.defaultCityCode,
        adCode: String = XiaohaCloudConfig.defaultAdCode,
        pollIntervalSec: Double = 60.0
    ) {
        self.enabled = enabled
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.ticket = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        self.batteryNo = batteryNo.trimmingCharacters(in: .whitespacesAndNewlines)
        let city = cityCode.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cityCode = city.isEmpty ? XiaohaCloudConfig.defaultCityCode : city
        let ad = adCode.trimmingCharacters(in: .whitespacesAndNewlines)
        self.adCode = ad.isEmpty ? XiaohaCloudConfig.defaultAdCode : ad
        let interval = pollIntervalSec.isFinite ? pollIntervalSec : 60.0
        self.pollIntervalSec = min(max(interval, 30.0), 600.0)
    }

    public static let `default` = XiaohaCloudConfig()

    /// 开关打开且三要素齐全才发请求，避免空凭据反复打接口。
    public var isUsable: Bool {
        enabled && !token.isEmpty && !ticket.isEmpty && !batteryNo.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, token, ticket, batteryNo, cityCode, adCode, pollIntervalSec
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
            token: try c.decodeIfPresent(String.self, forKey: .token) ?? XiaohaCloudConfig.defaultToken,
            ticket: try c.decodeIfPresent(String.self, forKey: .ticket) ?? XiaohaCloudConfig.defaultTicket,
            batteryNo: try c.decodeIfPresent(String.self, forKey: .batteryNo) ?? XiaohaCloudConfig.defaultBatteryNo,
            cityCode: try c.decodeIfPresent(String.self, forKey: .cityCode) ?? XiaohaCloudConfig.defaultCityCode,
            adCode: try c.decodeIfPresent(String.self, forKey: .adCode) ?? XiaohaCloudConfig.defaultAdCode,
            pollIntervalSec: try c.decodeIfPresent(Double.self, forKey: .pollIntervalSec) ?? 60.0
        )
    }
}

/// 云端一次拉取的结果（`switchpower.user.getBatteryLifeInfo`）。
public struct XiaohaCloudBatterySample: Sendable, Equatable {
    public let percent: Int
    /// 电池 BMS 上报到平台的时间（毫秒时间戳，可能为 0/缺省）。
    public let reportTimeMs: Double?
    public let level: Int?
    public let fetchedAt: Date

    public init(percent: Int, reportTimeMs: Double?, level: Int?, fetchedAt: Date = Date()) {
        self.percent = min(max(percent, 0), 100)
        self.reportTimeMs = reportTimeMs
        self.level = level
        self.fetchedAt = fetchedAt
    }

    /// 数据在平台侧的上报时间；`reportTime` 缺失或异常时回退到本次拉取时间。
    public var reportDate: Date {
        guard let ms = reportTimeMs, ms > 1_000_000_000_000 else { return fetchedAt }
        return Date(timeIntervalSince1970: ms / 1000.0)
    }
}

public enum XiaohaCloudError: Error, LocalizedError, Equatable {
    case notConfigured
    case credentialExpired
    case api(code: Int, message: String)
    case transport(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先填写 token / ticket / 电池编号"
        case .credentialExpired:
            return "凭据失效(code 103)，请重新抓包哈啰 App 更新 token / ticket"
        case .api(let code, let message):
            let suffix = message.isEmpty ? "" : " \(message)"
            return "接口返回 code=\(code)\(suffix)"
        case .transport(let detail):
            return "网络错误：\(detail)"
        case .invalidResponse:
            return "云端返回格式异常"
        }
    }
}

/// 哈啰换电云端电量客户端：POST `switchpowerapi.hellobike.com/api?<action>`，明文 JSON，无签名。
public final class HellobikeCloudClient: @unchecked Sendable {
    public static let baseURLString = "https://switchpowerapi.hellobike.com/api"
    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6_1 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Mobile/15E148; app=easybike; version=7.0.53; webContainer=realm_3.0.0"

    private let session: URLSession

    public init(timeoutSec: TimeInterval = 12.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = max(5.0, timeoutSec)
        cfg.timeoutIntervalForResource = max(5.0, timeoutSec) + 4.0
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    /// 拉取绑定电池的当前电量。成功返回 0..100 的百分比；凭据过期抛 `.credentialExpired`。
    public func fetchBatteryLife(config: XiaohaCloudConfig) async throws -> XiaohaCloudBatterySample {
        guard config.isUsable else { throw XiaohaCloudError.notConfigured }
        let action = "switchpower.user.getBatteryLifeInfo"
        let batteryNo = config.batteryNo
        // 公共字段与 Scriptable 脚本保持一致；waitBatteryLifeCmdResultFlag 让服务端等 BMS 回包后再返回
        let body: [String: Any] = [
            "systemCode": "61",
            "version": "6.40.10",
            "appVersion": "7.0.53",
            "action": action,
            "token": config.token,
            "ticket": config.ticket,
            "chaosChangeBattery": true,
            "os": "iOS",
            "appName": "AppHelloPowerAliMP",
            "waitBatteryLifeCmdResultFlag": true,
            "cityCode": config.cityCode,
            "batteries": [["batteryNo": batteryNo]]
        ]
        guard let url = URL(string: "\(Self.baseURLString)?\(action)") else {
            throw XiaohaCloudError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("63", forHTTPHeaderField: "systemCode")
        request.setValue("https://m.hellobike.com", forHTTPHeaderField: "Origin")
        request.setValue("https://m.hellobike.com/", forHTTPHeaderField: "Referer")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw XiaohaCloudError.transport(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw XiaohaCloudError.transport("HTTP \(http.statusCode)")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw XiaohaCloudError.invalidResponse
        }
        let code = Self.intValue(root["code"]) ?? -1
        if code == 103 { throw XiaohaCloudError.credentialExpired }
        guard code == 0 else {
            throw XiaohaCloudError.api(code: code, message: (root["msg"] as? String) ?? "")
        }
        guard let payload = root["data"] as? [String: Any],
              let bindList = payload["bindBatteries"] as? [[String: Any]] else {
            throw XiaohaCloudError.api(code: 0, message: "返回中没有 bindBatteries")
        }
        let entry = bindList.first(where: { Self.stringValue($0["batteryNo"]) == batteryNo }) ?? bindList.first
        guard let battery = entry else {
            throw XiaohaCloudError.api(code: 0, message: "绑定列表为空")
        }
        // hidedBatteryLife 是平台对外口径（部分电池隐藏真实电量时用它），缺省再用 batteryLife
        guard let rawPercent = Self.doubleValue(battery["hidedBatteryLife"]) ?? Self.doubleValue(battery["batteryLife"]) else {
            throw XiaohaCloudError.api(code: 0, message: "未返回电量字段")
        }
        return XiaohaCloudBatterySample(
            percent: Int(rawPercent.rounded()),
            reportTimeMs: Self.doubleValue(battery["reportTime"]),
            level: Self.intValue(battery["level"]),
            fetchedAt: Date()
        )
    }

    // MARK: - 宽松字段解析（云端数字可能是 Int / Double / String）

    private static func doubleValue(_ any: Any?) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let s = any as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }
}
