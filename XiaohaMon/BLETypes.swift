// BLETypes.swift
// XiaohaMon - 小哈电量助手
//
// 本文件是独立于 NinebotDash 的最小适配层：定义 Vendor 驱动层所需的
// BLEAdapterState / BLEDiscoveredDevice 两个共享类型（字段与上游 NinebotDash
// 同名类型保持兼容，仅去掉 Ninebot 车机专属字段）。
//
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// 蓝牙适配器状态（与 CoreBluetooth 的 CBManagerState 对应）。
public enum BLEAdapterState: String, Sendable, Equatable {
    case unknown
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
}

/// 扫描发现的 BLE 外设快照（驱动层 matchConfidence 只消费这些字段）。
public struct BLEDiscoveredDevice: Identifiable, Sendable, Equatable {
    public enum NameSource: Int, Sendable {
        case placeholder, cached, advertised
    }

    public let id: String
    public let name: String
    public let rssi: Int
    public let advertisesNUS: Bool
    public let advertisedServiceUUIDs: [String]
    public let manufacturerIDs: [UInt16]
    public let manufacturerDataHex: String?
    public let isConnectable: Bool
    public let nameSource: NameSource

    public init(
        id: String,
        name: String,
        rssi: Int,
        advertisesNUS: Bool = false,
        advertisedServiceUUIDs: [String] = [],
        manufacturerIDs: [UInt16] = [],
        manufacturerDataHex: String? = nil,
        isConnectable: Bool = true,
        nameSource: NameSource = .advertised
    ) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.advertisesNUS = advertisesNUS
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.manufacturerIDs = manufacturerIDs
        let trimmed = manufacturerDataHex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.manufacturerDataHex = (trimmed?.isEmpty == false) ? trimmed : nil
        self.isConnectable = isConnectable
        self.nameSource = nameSource
    }
}
