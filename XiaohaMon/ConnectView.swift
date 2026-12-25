// ConnectView.swift
// XiaohaMon - 小哈电量助手
//
// 连接页：小哈锂电广播（开关 / 扫描间隔 / 绑定选择器）+ 智能BMS直连（品牌 / 扫描 / 连接）。
//
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct ConnectView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        NavigationView {
            Form {
                xiaohaSection
                bmsSection
                cloudSection
            }
            .navigationTitle("连接")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: Binding(
                get: { app.xiaohaPickerOpen },
                set: { app.setXiaohaPickerOpen($0) }
            )) {
                XiaohaPickerSheet()
                    .environmentObject(app)
            }
            .sheet(isPresented: Binding(
                get: { app.bmsSheetOpen },
                set: { open in
                    app.bmsSheetOpen = open
                    if !open { app.stopBMSDiscovery() }
                }
            )) {
                BMSPickerSheet()
                    .environmentObject(app)
            }
            .sheet(isPresented: Binding(
                get: { app.probeSheetOpen },
                set: { app.probeSheetOpen = $0 }
            )) {
                GattProbeSheet()
                    .environmentObject(app)
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 小哈区块

    private var xiaohaSection: some View {
        Section {
            Toggle("小哈锂电广播读取", isOn: Binding(
                get: { app.settings.xiaohaEnabled },
                set: { enabled in
                    var next = app.settings
                    next.xiaohaEnabled = enabled
                    app.settings = next
                }
            ))
            if app.settings.xiaohaEnabled {
                Picker("扫描间隔", selection: Binding(
                    get: { Int(app.settings.xiaohaScanIntervalSec) },
                    set: { sec in
                        var next = app.settings
                        next.xiaohaScanIntervalSec = Double(sec)
                        app.settings = next
                    }
                )) {
                    Text("15 秒").tag(15)
                    Text("20 秒").tag(20)
                    Text("30 秒").tag(30)
                    Text("60 秒").tag(60)
                }
                xiaohaBindRow
                Button {
                    app.triggerXiaohaScanNow()
                } label: {
                    Label("立即扫描一次", systemImage: "arrow.triangle.2.circlepath")
                }
                if app.settings.xiaohaBoundPrefix != nil {
                    Button {
                        app.startGattProbe()
                        app.probeSheetOpen = true
                    } label: {
                        Label(app.probeRunning ? "探测中…" : "GATT 探测（逆向数据口）", systemImage: "stethoscope")
                    }
                    .disabled(app.probeRunning)
                    Button {
                        app.startAdvCapture()
                        app.probeSheetOpen = true
                    } label: {
                        Label("广播抓包（6 秒，靠近电池）", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(app.probeRunning)
                }
            }
        } header: {
            Text("小哈锂电广播")
        } footer: {
            Text("小哈电池通过 BLE 广播名（HBB…SOCxxx）对外公布电量，无需配对。绑定一块电池可防止路过车辆串台；电压电流需另接 BMS。")
        }
    }

    private var xiaohaBindRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("绑定电池")
                    .font(.subheadline)
                if let prefix = app.settings.xiaohaBoundPrefix {
                    Text(prefix)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                } else {
                    Text("未绑定（自动跟随最近电池）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            if app.settings.xiaohaBoundPrefix != nil {
                Button("解绑", role: .destructive) {
                    app.unbindXiaoha()
                }
                .buttonStyle(.borderless)
            }
            Button("选择") {
                app.setXiaohaPickerOpen(true)
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: BMS 区块

    private var bmsSection: some View {
        Section {
            Picker("BMS 品牌", selection: Binding(
                get: { app.bmsConfig.kind },
                set: { kind in
                    var next = app.bmsConfig
                    next.kind = kind
                    app.bmsConfig = next
                }
            )) {
                ForEach(BMSKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            Text(app.bmsConfig.kind.subtitle)
                .font(.caption2)
                .foregroundColor(.secondary)

            HStack {
                statusLine
                Spacer()
                if app.bmsState.isConnected {
                    Button("断开", role: .destructive) {
                        app.disconnectBMS()
                    }
                    .buttonStyle(.borderless)
                } else {
                    Button(app.bmsConfig.isDeviceConfigured ? "重新连接" : "连接") {
                        if app.bmsConfig.isDeviceConfigured {
                            app.connectBMS()
                        } else {
                            app.openBMSPicker()
                        }
                    }
                    .buttonStyle(.borderless)
                }
                Button(app.bmsDiscoveryRunning ? "停止扫描" : "扫描设备") {
                    if app.bmsDiscoveryRunning {
                        app.stopBMSDiscovery()
                        app.bmsSheetOpen = false
                    } else {
                        app.openBMSPicker()
                    }
                }
                .buttonStyle(.borderless)
            }

            if !app.bmsConfig.deviceNameHint.isEmpty {
                HStack {
                    Text("已配对").font(.caption).foregroundColor(.secondary)
                    Text(app.bmsConfig.deviceNameHint)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                    Spacer()
                    Button("清除配对", role: .destructive) {
                        app.resetBMSPairing()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            Toggle("反转电流方向", isOn: Binding(
                get: { app.bmsConfig.invertCurrentDirection },
                set: { invert in
                    var next = app.bmsConfig
                    next.invertCurrentDirection = invert
                    app.bmsConfig = next
                }
            ))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("轮询间隔")
                    Spacer()
                    Text(String(format: "%.1f 秒", app.bmsConfig.pollIntervalSec))
                        .foregroundColor(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { app.bmsConfig.pollIntervalSec },
                        set: { v in
                            var next = app.bmsConfig
                            next.pollIntervalSec = v
                            app.bmsConfig = next
                        }
                    ),
                    in: 1.5...10.0,
                    step: 0.5
                )
            }
        } header: {
            Text("智能 BMS / 计量模块直连")
        } footer: {
            Text("支持极空(JK)、嘉佰达/小象(JBD)、蚂蚁(ANT)、达锂/百衡(Daly)、天邦达、彦阳、蓝宝、陆行、里德计量器，默认自动识别。连接后实时读取电压 / 电流 / 功率 / SOC / 单体电压 / 温度（严格只读）。")
        }
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: 云端兜底区块

    private var cloudSection: some View {
        Section {
            Toggle("云端兜底（哈啰换电）", isOn: Binding(
                get: { app.cloudConfig.enabled },
                set: { enabled in
                    var next = app.cloudConfig
                    next.enabled = enabled
                    app.cloudConfig = next
                    if enabled { app.refreshCloudNow() }
                }
            ))
            if app.cloudConfig.enabled {
                TextField("电池编号 batteryNo（如 8905088038）", text: Binding(
                    get: { app.cloudConfig.batteryNo },
                    set: { v in
                        var next = app.cloudConfig
                        next.batteryNo = v
                        app.cloudConfig = next
                    }
                ))
                .keyboardType(.numberPad)
                .autocorrectionDisabled()
                TextField("token（哈啰 App 抓包获取）", text: Binding(
                    get: { app.cloudConfig.token },
                    set: { v in
                        var next = app.cloudConfig
                        next.token = v
                        app.cloudConfig = next
                    }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                TextField("ticket（哈啰 App 抓包获取）", text: Binding(
                    get: { app.cloudConfig.ticket },
                    set: { v in
                        var next = app.cloudConfig
                        next.ticket = v
                        app.cloudConfig = next
                    }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                TextField("城市码 cityCode（默认 010）", text: Binding(
                    get: { app.cloudConfig.cityCode },
                    set: { v in
                        var next = app.cloudConfig
                        next.cityCode = v
                        app.cloudConfig = next
                    }
                ))
                .keyboardType(.numberPad)
                .autocorrectionDisabled()

                HStack {
                    cloudStatusLine
                    Spacer()
                    Button {
                        app.refreshCloudNow()
                    } label: {
                        if app.cloudRefreshing {
                            ProgressView()
                        } else {
                            Label("立即刷新", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(!app.cloudConfig.isReady || app.cloudRefreshing)
                }
            }
        } header: {
            Text("云端兜底")
        } footer: {
            Text("蓝牙断开时自动从哈啰换电云端读取电池电量（BLE 恢复后自动切回）。token/ticket 从哈啰 App 抓包获取，会过期（code 103），过期后重新抓包更新。实测哈啰将电压/电流/单体压差等实时数据接口（sell.*）限制为商家权限（code 100），普通租赁账号只能拿到电量与租赁规格。")
        }
    }

    private var cloudStatusLine: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(cloudStatusColor)
                .frame(width: 8, height: 8)
            Text(cloudStatusText)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }

    private var cloudStatusText: String {
        guard let state = app.cloudState else { return "尚未拉取" }
        if let err = state.lastError, !err.isEmpty { return err }
        if state.bmsAccessDenied {
            return state.percent.map { "云端 \($0)% · 实时数据接口无权限" } ?? "实时数据接口无权限"
        }
        guard let pct = state.percent else { return "无电量数据" }
        let time = state.reportTime.map {
            " 上报 " + $0.formatted(date: .omitted, time: .shortened)
        } ?? ""
        return "云端 \(pct)%\(time)"
    }

    private var cloudStatusColor: Color {
        guard let state = app.cloudState else { return .gray }
        if state.lastError != nil { return .red }
        if state.bmsAccessDenied { return .orange }
        if state.isFresh(config: app.cloudConfig) { return .green }
        return .orange
    }

    private var statusText: String {
        switch app.bmsState {
        case .disconnected: return "未连接"
        case .scanning: return "正在搜索…"
        case .connecting: return "正在连接…"
        case .connected(let name): return name.isEmpty ? "已连接" : "已连接 \(name)"
        case .reconnecting(let attempt, let reason): return "重连第\(attempt)次（\(reason)）"
        case .error(let message): return message
        }
    }

    private var statusColor: Color {
        switch app.bmsState {
        case .connected: return .green
        case .scanning, .connecting, .reconnecting: return .orange
        case .error: return .red
        case .disconnected: return .gray
        }
    }
}

// MARK: - 小哈绑定选择器

struct XiaohaPickerSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                if app.discoveredXiaoha.isEmpty {
                    HStack {
                        ProgressView()
                        Text("正在扫描附近小哈电池（广播名 HBB…SOCxxx）…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                ForEach(app.discoveredXiaoha, id: \.devicePrefix) { reading in
                    Button {
                        app.bindXiaoha(reading)
                        app.setXiaohaPickerOpen(false)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(reading.rawName)
                                    .font(.body.monospaced())
                                    .foregroundColor(.primary)
                                Text("\(reading.rssi) dBm")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text("\(reading.percent)%")
                                .font(.title3.weight(.bold))
                                .foregroundColor(socColor(reading.percent))
                        }
                    }
                }
            }
            .navigationTitle("选择小哈电池")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        app.setXiaohaPickerOpen(false)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        app.triggerXiaohaScanNow()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func socColor(_ p: Int) -> Color {
        if p >= 60 { return .green }
        if p >= 30 { return .orange }
        return .red
    }
}

// MARK: - GATT 探测报告

struct GattProbeSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if app.probeRunning {
                        HStack {
                            ProgressView()
                            Text("连接电池并枚举 GATT 中（约 10~30 秒，请让电池在身边）…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    if app.probeReport.isEmpty && !app.probeRunning {
                        Text("尚未开始。关闭此页回到连接页点「GATT 探测」。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text(app.probeReport.isEmpty ? " " : app.probeReport)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .navigationTitle("GATT 探测报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("重跑") {
                        app.startGattProbe()
                    }
                    .disabled(app.probeRunning)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - BMS 选择器

struct BMSPickerSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                if app.discoveredBMS.isEmpty {
                    HStack {
                        ProgressView()
                        Text("正在扫描…请确保 BMS 蓝牙已开启且未被他机占用")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                ForEach(app.discoveredBMS) { device in
                    Button {
                        app.selectBMS(device)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name.isEmpty ? device.id : device.name)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Text(device.advertisedServiceUUIDs.prefix(3).joined(separator: " · "))
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if let infer = BMSDriverRegistry.inferKind(for: device) {
                                Badge(text: infer.kind.shortBadge, color: .purple)
                            }
                            Text("\(device.rssi)")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("选择 BMS / 计量模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
