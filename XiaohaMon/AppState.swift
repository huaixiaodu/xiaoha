// AppState.swift
// XiaohaMon - 小哈电量助手
//
// 应用状态中枢：持有统一 BLE 引擎 + SmartBMSBLEClient + BatteryTelemetryResolver，
// 负责设置持久化、小哈绑定管理、电量来源仲裁与日志收集。
//
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {

    // MARK: - Published 状态

    @Published var adapterState: BLEAdapterState = .unknown
    @Published var resolved: ResolvedBatteryState = ResolvedBatteryState()
    @Published var xiaohaLatest: XiaohaBatteryReading?
    @Published var discoveredXiaoha: [XiaohaBatteryReading] = []
    @Published var discoveredBMS: [BLEDiscoveredDevice] = []
    @Published var bmsState: BMSConnectionState = .disconnected
    @Published var bmsTelemetry = BMSTelemetry()
    @Published var bmsDeviceName: String?
    @Published var logs: [String] = []
    @Published var isForeground = true
    @Published var bmsDiscoveryRunning = false
    @Published var xiaohaPickerOpen = false
    @Published var bmsSheetOpen = false

    @Published var settings: BatterySettingsConfig {
        didSet {
            persist(settings, key: Self.settingsKey)
            transport.configureXiaoha(
                enabled: settings.xiaohaEnabled,
                intervalSec: settings.xiaohaScanIntervalSec,
                boundPrefix: settings.xiaohaBoundPrefix,
                boundDeviceID: settings.xiaohaBoundDeviceID
            )
            resolve()
        }
    }

    @Published var bmsConfig: BMSConfig {
        didSet {
            persist(bmsConfig, key: Self.bmsKey)
            bmsClient.updateConfig(bmsConfig)
            resolve()
        }
    }

    // MARK: - 引擎

    private let transport = CoreBluetoothBMS()
    private lazy var bmsClient = SmartBMSBLEClient(transport: transport)
    private let resolver = BatteryTelemetryResolver()
    private var refreshTimer: Timer?

    private static let settingsKey = "xiaohamon.settings.battery.v1"
    private static let bmsKey = "xiaohamon.settings.bms.v1"

    // MARK: - 生命周期

    init() {
        settings = Self.load(BatterySettingsConfig.self, key: Self.settingsKey) ?? BatterySettingsConfig(xiaohaEnabled: false, xiaohaScanIntervalSec: 20.0)
        bmsConfig = Self.load(BMSConfig.self, key: Self.bmsKey) ?? BMSConfig()
        wireTransport()
        wireBMSClient()
        transport.configureXiaoha(
            enabled: settings.xiaohaEnabled,
            intervalSec: settings.xiaohaScanIntervalSec,
            boundPrefix: settings.xiaohaBoundPrefix,
            boundDeviceID: settings.xiaohaBoundDeviceID
        )
        bmsClient.updateConfig(bmsConfig)
        // 已绑定过 BMS：启动后自动恢复连接
        if bmsConfig.enabled, bmsConfig.isDeviceConfigured {
            bmsClient.connect(config: bmsConfig)
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        resolve()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        let fg = (phase == .active)
        isForeground = fg
        transport.setAppInBackground(!fg)
        // BMS 连接在后台保持轮询（依赖 bluetooth-central 后台模式）
        bmsClient.setBackgroundStandbyMode(false)
        resolve()
    }

    private func tick() {
        adapterState = transport.adapterState
        resolve()
    }

    // MARK: - 小哈绑定

    func bindXiaoha(_ reading: XiaohaBatteryReading) {
        var next = settings
        next.xiaohaEnabled = true
        next.xiaohaBoundPrefix = reading.devicePrefix
        next.xiaohaBoundDeviceID = reading.deviceID
        settings = next
        xiaohaLatest = reading
        appendLog("已绑定小哈电池 \(reading.devicePrefix)（\(reading.percent)%）")
        transport.triggerXiaohaScanNow()
    }

    func unbindXiaoha() {
        var next = settings
        next.xiaohaBoundPrefix = nil
        next.xiaohaBoundDeviceID = nil
        settings = next
        xiaohaLatest = nil
        appendLog("已解绑小哈电池")
        resolve()
    }

    func triggerXiaohaScanNow() {
        transport.triggerXiaohaScanNow()
    }

    /// 打开 / 关闭小哈绑定选择器（选择器打开期间保持连续扫描）。
    func setXiaohaPickerOpen(_ open: Bool) {
        xiaohaPickerOpen = open
        if open { discoveredXiaoha.removeAll() }
        transport.setXiaohaPickerActive(open)
    }

    // MARK: - BMS 连接

    func startBMSDiscovery() {
        discoveredBMS.removeAll()
        bmsDiscoveryRunning = true
        transport.startScan()
    }

    func openBMSPicker() {
        bmsSheetOpen = true
        startBMSDiscovery()
    }

    func connectBMS() {
        bmsClient.connect(config: bmsConfig)
    }

    func stopBMSDiscovery() {
        bmsDiscoveryRunning = false
        transport.stopScan()
    }

    func selectBMS(_ device: BLEDiscoveredDevice) {
        stopBMSDiscovery()
        var next = bmsConfig
        next.enabled = true
        next.preferredDeviceID = device.id
        next.deviceNameHint = device.name
        bmsConfig = next
        bmsClient.connect(config: next)
    }

    func disconnectBMS() {
        bmsClient.disconnect()
    }

    func resetBMSPairing() {
        bmsClient.disconnect()
        var next = bmsConfig
        next.preferredDeviceID = nil
        next.deviceNameHint = ""
        next.enabled = false
        bmsConfig = next
        bmsTelemetry = BMSTelemetry()
        appendLog("已清除 BMS 配对信息")
    }

    // MARK: - 电量仲裁

    private func resolve() {
        let uptime = ProcessInfo.processInfo.systemUptime
        resolved = resolver.resolve(
            isDemoMode: false,
            demoPercent: nil,
            demoVoltage: nil,
            bleConnected: false,
            bleBatteryPercent: nil,
            bleVoltageVolts: nil,
            blePowerWatts: nil,
            xiaohaReading: xiaohaLatest,
            config: settings,
            uptime: uptime,
            allowStaleXiaohaHold: !isForeground,
            bmsEnabled: bmsConfig.enabled,
            bmsConnected: bmsState.isConnected,
            bmsTelemetry: bmsTelemetry,
            bmsDeviceName: bmsDeviceName
        )
    }

    // MARK: - 回调接线

    private func wireTransport() {
        transport.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(msg) }
        }
        transport.onXiaohaReading = { [weak self] reading in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.xiaohaLatest = reading
                self.upsertXiaoha(reading)
                self.resolve()
            }
        }
        transport.onXiaohaDevice = { [weak self] reading in
            Task { @MainActor [weak self] in self?.upsertXiaoha(reading) }
        }
        transport.onDiscoveredDevice = { [weak self] device in
            Task { @MainActor [weak self] in
                guard let self, self.bmsDiscoveryRunning else { return }
                if let idx = self.discoveredBMS.firstIndex(where: { $0.id == device.id }) {
                    self.discoveredBMS[idx] = device
                } else {
                    self.discoveredBMS.append(device)
                }
                self.discoveredBMS.sort { $0.rssi > $1.rssi }
                if self.discoveredBMS.count > 40 {
                    self.discoveredBMS.removeLast(self.discoveredBMS.count - 40)
                }
            }
        }
    }

    private func upsertXiaoha(_ reading: XiaohaBatteryReading) {
        if let idx = discoveredXiaoha.firstIndex(where: { $0.devicePrefix == reading.devicePrefix }) {
            discoveredXiaoha[idx] = reading
        } else {
            discoveredXiaoha.append(reading)
        }
        discoveredXiaoha.sort { $0.rssi > $1.rssi }
        if discoveredXiaoha.count > 20 {
            discoveredXiaoha.removeLast(discoveredXiaoha.count - 20)
        }
    }

    private func wireBMSClient() {
        bmsClient.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in self?.appendLog(msg) }
        }
        bmsClient.onStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bmsState = state
                self.resolve()
            }
        }
        bmsClient.onTelemetryUpdated = { [weak self] telemetry in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bmsTelemetry = telemetry
                self.resolve()
            }
        }
        bmsClient.onConnectedDeviceUpdated = { [weak self] name, deviceID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bmsDeviceName = name
                // 首次连接成功后固化 deviceID，后续免扫描自动重连
                if self.bmsConfig.preferredDeviceID != deviceID {
                    var next = self.bmsConfig
                    next.preferredDeviceID = deviceID
                    next.deviceNameHint = name
                    self.bmsConfig = next
                }
            }
        }
    }

    // MARK: - 日志

    func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.insert("[\(formatter.string(from: Date()))] \(message)", at: 0)
        if logs.count > 200 {
            logs.removeLast(logs.count - 200)
        }
    }

    // MARK: - 持久化

    private func persist<T: Codable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<T: Codable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
