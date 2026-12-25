// Components.swift
// XiaohaMon - 小哈电量助手
//
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

// MARK: - SOC 圆环仪表

struct SocRingGauge: View {
    let percent: Int?
    var estimated: Bool = false

    private var color: Color {
        guard let p = percent else { return .secondary }
        if p >= 60 { return .green }
        if p >= 30 { return .orange }
        return .red
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.15), lineWidth: 14)
            Circle()
                .trim(from: 0, to: CGFloat((percent ?? 0)) / 100.0)
                .stroke(color, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.4), value: percent)
            VStack(spacing: 2) {
                Text(percent.map { estimated ? "~\($0)" : "\($0)" } ?? "--")
                    .font(.system(size: 56, weight: .heavy, design: .rounded))
                    .foregroundColor(color)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text(percent != nil ? "%" : "无数据")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: 190, height: 190)
        .accessibilityLabel("电池电量")
    }
}

// MARK: - 数据卡片

struct StatCard: View {
    let title: String
    let value: String
    let unit: String
    let icon: String
    var tint: Color = .blue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundColor(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(unit)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }
}

// MARK: - 徽标

struct Badge: View {
    let text: String
    var color: Color = .blue

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundColor(color)
    }
}

// MARK: - 单体电压条

struct CellBarRow: View {
    let index: Int
    let volts: Double
    let range: ClosedRange<Double>

    private var fraction: Double {
        let span = max(range.upperBound - range.lowerBound, 0.001)
        return min(max((volts - range.lowerBound) / span, 0.02), 1.0)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(String(format: "#%02d", index + 1))
                .font(.caption2.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 30, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.12))
                    Capsule()
                        .fill(volts == range.lowerBound ? Color.orange : Color.blue)
                        .frame(width: max(geo.size.width * fraction, 8))
                }
            }
            .frame(height: 12)
            Text(String(format: "%.3fV", volts))
                .font(.caption2.monospacedDigit())
                .foregroundColor(.primary)
                .frame(width: 62, alignment: .trailing)
        }
    }
}

// MARK: - 状态芯片

struct StatusChip: View {
    let title: String
    let on: Bool?
    var onColor: Color = .green

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.caption2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
    }

    private var color: Color {
        switch on {
        case .some(true): return onColor
        case .some(false): return .secondary
        case .none: return .gray
        }
    }
}
