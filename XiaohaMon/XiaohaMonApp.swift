// XiaohaMonApp.swift
// XiaohaMon - 小哈电量助手
//
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

@main
struct XiaohaMonApp: App {
    @StateObject private var app = AppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(app)
        }
        .onChange(of: scenePhase) { phase in
            app.handleScenePhase(phase)
        }
    }
}
