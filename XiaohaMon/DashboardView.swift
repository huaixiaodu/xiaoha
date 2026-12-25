// DashboardView.swift
// XiaohaMon - 小哈电量助手
//
// 主仪表页：大字号 SOC + 电压 / 电流 / 功率 / 单体电压 / 温度 / MOS 状态。
//
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    headerCard
                    electricCards
                    if app.bmsState.isConnected, app.bmsTelemetry.hasValidBatteryData {
                        bmsDetailCard
                    }
                    if app.resolved.sourceKind == .xiaohaBLE {
                        xiaohaCard
                    }
                    if app.resolved.sourceKind == .hellobikeCloud {
                        cloudCard
                    }
                    if app.resolved.sourceKind == .none {
                        emptyCard
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .refreshable { await app.refreshAll() }
            .navigationTitle("小哈电量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    adapterBadge
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 头部

    private var adapterBadge: some View {
        let text: String
        switch app.adapterState {
        case .poweredOn: text = "蓝牙 ✓"
        case .poweredOff: text = "蓝牙关"
        case .unauthorized: text = "未授权"
        case .unsupported: text = "不支持"
        case .unknown: text = "…"
        }
        return Badge(text: text, color: app.adapterState == .poweredOn ? .green : .gray)
    }

    private var headerCard: some View {
        VStack(spacing: 10) {
            SocRingGauge(percent: app.resolved.percent, estimated: app.resolved.isEstimated)
            HStack(spacing: 8) {
                Badge(text: sourceTag, color: sourceColor)
                if let name = sourceDeviceName {
                    Text(name)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            if let age = ageText {
                Text(age)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var sourceTag: String {
        switch app.resolved.sourceKind {
        case .xiaohaBLE: return "小哈广播"
        case .smartBMS: return "BMS 直连"
        case .vehicleBLE: return "车机蓝牙"
        case .voltageEstimated: return "电压估算"
        case .hellobikeCloud: return "哈啰云端"
        case .demo: return "演示"
        case .none: return "无数据"
        }
    }

    private var sourceColor: Color {
        switch app.resolved.sourceKind {
        case .xiaohaBLE: return .mint
        case .smartBMS: return .purple
        case .voltageEstimated: return .orange
        case .hellobikeCloud: return .cyan
        default: return .gray
        }
    }

    private var sourceDeviceName: String? {
        switch app.resolved.sourceKind {
        case .xiaohaBLE: return app.resolved.xiaohaDeviceName ?? app.bmsDeviceName
        case .smartBMS: return app.bmsDeviceName
        case .hellobikeCloud: return app.resolved.bmsDeviceName
        default: return nil
        }
    }

    private var ageText: String? {
        switch app.resolved.sourceKind {
        case .hellobikeCloud:
            if let age = app.resolved.xiaohaAgeSec {
                return "云端数据 \(Int(age))s 前上报"
            }
            return nil
        default:
            if let age = app.resolved.xiaohaAgeSec {
                return "广播更新于 \(Int(age))s 前"
            }
            if let updated = app.bmsTelemetry.lastUpdatedAt, app.bmsState.isConnected {
                let age = Date().timeIntervalSince(updated)
                return "BMS 数据更新于 \(Int(age))s 前"
            }
            return nil
        }
    }

    // MARK: 电压 / 电流 / 功率

    private var electricCards: some View {
        let voltage = app.displayVoltage
        let current = app.displayCurrent
        let power = app.displayPowerWatts
        let charging = (current ?? 0) > 0.05

        return VStack(spacing: 10) {
            HStack(spacing: 10) {
                StatCard(
                    title: "电压",
                    value: voltage.map { String(format: "%.2f", $0) } ?? "--",
                    unit: "V",
                    icon: "bolt.horizontal.fill",
                    tint: .blue
                )
                StatCard(
                    title: "电流",
                    value: current.map { String(format: "%+.2f", $0) } ?? "--",
                    unit: "A",
                    icon: "arrow.left.arrow.right",
                    tint: charging ? .green : .orange
                )
            }
            HStack(spacing: 10) {
                StatCard(
                    title: charging ? "充电功率" : "放电功率",
                    value: power.map { String(format: "%.0f", abs($0)) } ?? "--",
                    unit: "W",
                    icon: "bolt.fill",
                    tint: charging ? .green : .red
                )
                StatCard(
                    title: "剩余容量",
                    value: app.displayRemainAh.map { String(format: "%.1f", $0) } ?? "--",
                    unit: "Ah",
                    icon: "battery.100",
                    tint: .mint
                )
            }
            if charging {
                Text("当前为充电 / 回充方向（电流为正）")
                    .font(.caption2)
                    .foregroundColor(.green)
            } else if let c = current, c < -0.05 {
                Text(String(format: "当前放电电流 %.2f A", -c))
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
    }

    // MARK: BMS 详情

    private var bmsDetailCard: some View {
        let t = app.bmsTelemetry
        let cells = t.cellVoltagesVolts
        let range = (cells.min().map { $0 - 0.02 } ?? 3.0)...(cells.max().map { $0 + 0.02 } ?? 4.3)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("BMS 详情")
                    .font(.headline)
                Spacer()
                if let label = t.detectedProtocolLabel {
                    Badge(text: label, color: .purple)
                } else if let kind = t.detectedKind {
                    Badge(text: kind.shortBadge, color: .purple)
                }
            }
            HStack(spacing: 8) {
                StatusChip(title: "充电MOS", on: t.chargeMosfetOn)
                StatusChip(title: "放电MOS", on: t.dischargeMosfetOn)
                StatusChip(title: "均衡中", on: t.balancingActive)
            }
            if let min = t.minCellVolts, let max = t.maxCellVolts {
                HStack(spacing: 12) {
                    Text(String(format: "单体最低 %.3fV", min)).font(.caption)
                    Text(String(format: "最高 %.3fV", max)).font(.caption)
                    if let delta = t.deltaCellMillivolts {
                        Text(String(format: "压差 %dmV", delta))
                            .font(.caption)
                            .foregroundColor(delta > 50 ? .orange : .secondary)
                    }
                }
            }
            if !cells.isEmpty {
                VStack(spacing: 4) {
                    ForEach(Array(cells.enumerated().prefix(24)), id: \.offset) { idx, v in
                        CellBarRow(index: idx, volts: v, range: range)
                    }
                }
            }
            if !t.temperaturesC.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(t.temperaturesC.enumerated()), id: \.offset) { idx, temp in
                        Text(String(format: "T%d %.1f℃", idx + 1, temp))
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color(.tertiarySystemFill)))
                    }
                    if let mos = t.mosfetTempC {
                        Text(String(format: "MOS %.1f℃", mos))
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color(.tertiarySystemFill)))
                    }
                }
            }
            HStack(spacing: 12) {
                if let cycles = t.cycleCount {
                    Text("循环 \(cycles) 次").font(.caption)
                }
                if t.peakPowerWatts > 0 {
                    Text(String(format: "峰值 %.0fW", t.peakPowerWatts)).font(.caption)
                }
                if t.peakRegenWatts < -0.5 {
                    Text(String(format: "回充峰值 %.0fW", -t.peakRegenWatts)).font(.caption)
                }
                if let design = t.designCapacityAh {
                    Text(String(format: "标称 %.0fAh", design)).font(.caption)
                }
            }
            .foregroundColor(.secondary)
            if let fault = t.faultSummary, !fault.isEmpty {
                Text("⚠️ \(fault)")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    // MARK: 小哈信息

    private var xiaohaCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("小哈锂电广播")
                .font(.headline)
            if let reading = app.xiaohaLatest {
                HStack {
                    Text("广播名").font(.caption).foregroundColor(.secondary)
                    Text(reading.rawName).font(.caption.monospaced())
                }
                HStack {
                    Text("信号强度").font(.caption).foregroundColor(.secondary)
                    Text("\(reading.rssi) dBm").font(.caption.monospacedDigit())
                    Spacer()
                    Badge(text: reading.rssi > -60 ? "近" : (reading.rssi > -75 ? "中" : "远"),
                          color: reading.rssi > -60 ? .green : (reading.rssi > -75 ? .orange : .gray))
                }
                Text("小哈广播仅携带电量百分比；电压 / 电流需在「连接」页绑定智能 BMS 或计量模块读取。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    // MARK: 云端兜底信息

    private var cloudCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("哈啰云端兜底")
                    .font(.headline)
                Spacer()
                if app.cloudRefreshing {
                    ProgressView().scaleEffect(0.7)
                }
                Badge(text: "BLE 断开时自动接管", color: .cyan)
            }
            if let state = app.cloudState {
                if let report = state.reportTime {
                    HStack {
                        Text("数据上报").font(.caption).foregroundColor(.secondary)
                        Text(report.formatted(date: .omitted, time: .shortened))
                            .font(.caption.monospacedDigit())
                    }
                }
                if let v = state.voltageV, let i = state.currentA {
                    HStack {
                        Text("镜像读数").font(.caption).foregroundColor(.secondary)
                        Text(String(format: "%.2fV · %.2fA", v, i))
                            .font(.caption.monospacedDigit())
                    }
                }
                if let mx = state.cellMaxV, let mn = state.cellMinV {
                    HStack {
                        Text("单体电压").font(.caption).foregroundColor(.secondary)
                        Text(String(format: "高 %.3fV · 低 %.3fV", mx, mn))
                            .font(.caption.monospacedDigit())
                    }
                }
                if !state.tempsC.isEmpty || state.mosTempC != nil {
                    HStack {
                        Text("温度").font(.caption).foregroundColor(.secondary)
                        Text(state.tempsC.map { String(format: "%.0f℃", $0) }
                            .joined(separator: " ")
                            + (state.mosTempC.map { String(format: " MOS %.0f℃", $0) } ?? ""))
                            .font(.caption.monospacedDigit())
                    }
                }
                if let cap = state.capacityAh {
                    HStack {
                        Text("容量口径").font(.caption).foregroundColor(.secondary)
                        Text(state.nameplateAh != nil && state.nameplateAh != state.skuAh
                             ? String(format: "%.0fAh（铭牌 %.0fAh）", cap, state.nameplateAh!)
                             : String(format: "%.0fAh（租赁规格）", cap))
                            .font(.caption)
                    }
                }
                if let err = state.lastError, !err.isEmpty {
                    Text("⚠️ 上次拉取失败：\(err)")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
            Text("BLE（小哈广播 / BMS 直连）不可用时自动从哈啰换电云端读取电池镜像数据；恢复蓝牙数据后自动切回。")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    // MARK: 空态

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "battery.0percent")
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text("暂无电量数据")
                .font(.headline)
            Text("前往「连接」页：\n· 开启小哈锂电广播读取并绑定电池\n· 或连接智能 BMS / 计量模块读取电压电流")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }
}
