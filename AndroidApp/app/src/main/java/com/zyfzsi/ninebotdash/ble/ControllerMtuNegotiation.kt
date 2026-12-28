// Copyright (c) 2026 Nice-Ljn <https://github.com/Nice-Ljn>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.ble

/**
 * Serializes controller MTU exchange before service discovery on the BLE transport worker.
 * BlueStone can truncate its 56-byte replies at the default MTU instead of sending the tail.
 * Each instance belongs to one GATT connection and must be cancelled when that connection closes.
 */
internal class ControllerMtuNegotiation(
    private val requestMtu: (Int) -> Boolean,
    private val scheduleTimeout: (Long, () -> Unit) -> (() -> Unit),
    private val discoverServices: () -> Unit,
    private val onLog: (String) -> Unit
) {
    companion object {
        const val REQUESTED_MTU = 247
        const val TIMEOUT_MS = 3_500L
    }

    private var started = false
    private var finished = false
    private var cancelTimeout: (() -> Unit)? = null

    fun start(skipRequest: Boolean) {
        if (started || finished) return
        started = true
        if (skipRequest) {
            discoverOnce()
            return
        }
        val accepted = runCatching { requestMtu(REQUESTED_MTU) }.getOrDefault(false)
        if (!accepted) {
            onLog("控制器 MTU 请求未被接受，按默认 MTU 继续发现服务…")
            discoverOnce()
            return
        }
        if (finished) return
        val cancellation = scheduleTimeout(TIMEOUT_MS) {
            if (!finished) {
                onLog("控制器 MTU 协商 3.5 秒无回调，继续发现服务…")
                discoverOnce()
            }
        }
        if (finished) cancellation() else cancelTimeout = cancellation
    }

    fun onMtuChanged(mtu: Int, success: Boolean) {
        if (!started || finished) return
        if (success && mtu >= 23) {
            onLog("控制器 ATT MTU 协商完成：$mtu（通知单包最多 ${mtu - 3} 字节），开始发现服务…")
        } else {
            onLog("控制器 MTU 协商失败，按默认 MTU 继续发现服务…")
        }
        discoverOnce()
    }

    fun cancel() {
        finished = true
        cancelTimeout?.invoke()
        cancelTimeout = null
    }

    private fun discoverOnce() {
        if (finished) return
        cancel()
        discoverServices()
    }
}
