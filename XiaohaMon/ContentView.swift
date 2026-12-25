// ContentView.swift
// XiaohaMon - 小哈电量助手
//
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        TabView {
            DashboardView()
                .tabItem { Label("仪表", systemImage: "gauge.medium") }
            ConnectView()
                .tabItem { Label("连接", systemImage: "antenna.radiowaves.left.and.right") }
            LogView()
                .tabItem { Label("日志", systemImage: "list.bullet.rectangle") }
        }
        .tint(.blue)
    }
}
