// SPDX-License-Identifier: GPL-3.0-or-later
// Ported from CarWithin's ReceiverConfiguration: only the fields the CarPlay input
// source actually reads, so the NinebotDash port stays independent of CarWithin's
// instrument outputs.
import Foundation
import Darwin
import Security

/// The part of the output frame where CarPlay draws its interface, given as margins in output pixels.
/// The rest of the frame stays black. NinebotDash uses it to keep CarPlay clear of the
/// dashboard firmware's own top bar (九号 5 寸: 848×44 at the top of the 848×480 canvas).
struct DisplayViewArea: Equatable {
    var left = 0
    var right = 0
    var top = 0
    var bottom = 0

    static let full = DisplayViewArea()
    /// CarPlay needs at least 320 points on each side; keep that much.
    static let minimumSide = 320

    var isFull: Bool { self == .full }

    struct Rect: Equatable {
        let x: Int, y: Int, width: Int, height: Int
    }

    /// Drawable area inside a `width`×`height` frame. Same clamping rules as CarWithin:
    /// margins are clamped so the area keeps at least `minimumSide` (or the whole frame when
    /// it is smaller) and even dimensions.
    func rect(width: Int, height: Int) -> Rect {
        if isFull { return Rect(x: 0, y: 0, width: width, height: height) }
        func fit(_ start: Int, _ end: Int, _ total: Int) -> (Int, Int) {
            let room = max(0, total - min(Self.minimumSide, total))
            let start = min(max(0, start), room) & ~1
            let end = min(max(0, end), room - start)
            return (start, (total - start - end) & ~1)
        }
        let (x, w) = fit(left, right, width)
        let (y, h) = fit(top, bottom, height)
        return Rect(x: x, y: y, width: w, height: h)
    }
}

/// Everything the CarPlay receiver side needs to describe itself to the iPhone.
struct CarPlaySourceConfig {
    var name = "NinebotDash"
    /// Local Wi-Fi IPv4 the iPhone connects back to (en0).
    var address: String
    /// Wi-Fi credentials sent in the iAP2 start-session message. The iPhone is
    /// already on this network (the user joined it), so they may stay empty.
    var ssid = ""
    var password = ""
    /// RTSP control port. Falls back to an ephemeral port when 7000 is busy.
    var port: UInt16 = 7000
    var width = 1024
    var height = 600
    var maxFPS = 30
    var videoCodec: VideoCodec = .h264
    var wifiChannel: UInt8 = 36
    /// NinebotDash forwards video only; keep the iPhone from opening audio streams.
    var audioEnabled = false
    var externalMapEnabled = false
    var usesLocalIOS16Compatibility = false
    var retriesLocalSourceAfterWiFiChange = false
    var rightHandDrive = false
    var widthPhysicalMM = CarPlayInfo.defaultWidthPhysicalMM
    var viewArea = DisplayViewArea.full
    var oemIconPNG: Data? = nil
    var oemIconLabel = "NinebotDash"
    let deviceID: String
    var carLinkVehiclePort: UInt16? = nil
    /// 排障开关：true 时不向本机 iAP2 发 0x4301 会话请求，只保留 `_airplay._tcp` 通告
    /// 与 RTSP 监听。用于二分定位：同机 CarPlay 模拟链路里，究竟哪一半会触发系统异常。
    var suppressSessionRequest = false

    /// Wi-Fi IPv4 (en0). Same rule CarWithin uses: the iPhone comes back over the
    /// same network, so the accessory address must be the Wi-Fi interface.
    static func wifiIPv4Address() -> String? {
        localIPv4Addresses(interface: "en0").first
    }

    static func localIPv4Addresses(interface: String? = nil, includeLinkLocal: Bool = false) -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard interface == nil || interface == name,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if interface != nil && ((!includeLinkLocal && value.hasPrefix("169.254.")) || value.hasPrefix("0.")) { continue }
                if name == "en0" { result.insert(value, at: 0) }
                else { result.append(value) }
            }
        }
        return result
    }

    /// Stable accessory MAC address, shared with CarWithin's storage key so a
    /// device that already paired CarPlay keeps the same accessory identity.
    static func persistentDeviceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: "receiverDeviceID") { return existing }
        let value = freshDeviceID()
        UserDefaults.standard.set(value, forKey: "receiverDeviceID")
        return value
    }

    /// 新的本机配件标识。iOS 16 上 iPhone 迟迟不回连时，换一个标识重试比重复发相同 0x4301 有效。
    static func freshDeviceID() -> String {
        var random = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        random[0] = (random[0] | 2) & 0xfe
        return random.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func adoptDeviceID(_ value: String) {
        guard UserDefaults.standard.string(forKey: "receiverDeviceID") != value else { return }
        UserDefaults.standard.set(value, forKey: "receiverDeviceID")
    }
}
