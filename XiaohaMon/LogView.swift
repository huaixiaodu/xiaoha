// LogView.swift
// XiaohaMon - 小哈电量助手
//
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct LogView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        NavigationView {
            List {
                if app.logs.isEmpty {
                    Text("暂无日志。蓝牙事件与 BMS 协议诊断信息会显示在这里。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                ForEach(Array(app.logs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.primary)
                }
            }
            .navigationTitle("日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("清空") {
                        app.logs.removeAll()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
