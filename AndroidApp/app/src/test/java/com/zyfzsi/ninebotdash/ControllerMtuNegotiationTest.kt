// Copyright (c) 2026 Nice-Ljn <https://github.com/Nice-Ljn>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash

import com.zyfzsi.ninebotdash.ble.ControllerMtuNegotiation
import com.zyfzsi.ninebotdash.core.controller.BSTControllerDriver
import com.zyfzsi.ninebotdash.core.controller.ExternalControllerKind
import com.zyfzsi.ninebotdash.core.controller.ExternalControllerRegistry
import org.junit.Assert.*
import org.junit.Test

class ControllerMtuNegotiationTest {
    @Test
    fun blueStoneWaitsForMtuBeforeDiscoveringServices() {
        for (negotiatedMtu in listOf(247, 517)) {
            val link = FakeLink()
            link.setup.start(BSTControllerDriver.BLE_PROFILE.skipMtuRequest)
            assertEquals(listOf("requestMtu(247)"), link.operations)
            assertEquals(3_500L, link.timeoutMs)
            link.setup.onMtuChanged(negotiatedMtu, success = true)
            assertEquals(listOf("requestMtu(247)", "discoverServices"), link.operations)
            assertTrue(link.timeoutCancelled)
        }
    }

    @Test
    fun profilesThatSkipMtuStillDiscoverImmediately() {
        val profiles = ExternalControllerKind.entries.map { ExternalControllerRegistry.profile(it) }
            .filter { it.skipMtuRequest }
        assertTrue(profiles.isNotEmpty())
        for (profile in profiles) {
            val link = FakeLink()
            link.setup.start(profile.skipMtuRequest)
            assertEquals(listOf("discoverServices"), link.operations)
            assertNull(link.timeoutMs)
        }
    }

    @Test
    fun rejectedRequestFallsBackWithoutWaitingForCallback() {
        val link = FakeLink(acceptRequest = false)
        link.setup.start(skipRequest = false)
        assertEquals(listOf("requestMtu(247)", "discoverServices"), link.operations)
        assertNull(link.timeoutMs)
    }

    @Test
    fun requestExceptionDoesNotLeaveSetupWaitingForever() {
        val link = FakeLink(throwOnRequest = true)
        link.setup.start(skipRequest = false)
        assertEquals(listOf("requestMtu(247)", "discoverServices"), link.operations)
        assertNull(link.timeoutMs)
    }

    @Test
    fun failedMtuCallbackContinuesAndCancelsTimeout() {
        val link = FakeLink()
        link.setup.start(skipRequest = false)
        link.setup.onMtuChanged(23, success = false)
        assertEquals(listOf("requestMtu(247)", "discoverServices"), link.operations)
        assertTrue(link.timeoutCancelled)
    }

    @Test
    fun timeoutContinuesAndLateCallbackCannotRestartDiscovery() {
        val link = FakeLink()
        link.setup.start(skipRequest = false)
        link.fireTimeout()
        link.setup.onMtuChanged(247, success = true)
        link.fireTimeout()
        assertEquals(listOf("requestMtu(247)", "discoverServices"), link.operations)
        assertTrue(link.timeoutCancelled)
    }

    @Test
    fun duplicateCallbacksAndCancelledTimeoutCannotRediscoverServices() {
        val link = FakeLink()
        link.setup.start(skipRequest = false)
        link.setup.onMtuChanged(247, success = true)
        link.setup.onMtuChanged(517, success = true)
        link.fireTimeout()
        assertEquals(listOf("requestMtu(247)", "discoverServices"), link.operations)
    }

    @Test
    fun disconnectedSessionIgnoresTimeoutAndCallbackWhileNewSessionCanConnect() {
        val oldLink = FakeLink()
        oldLink.setup.start(skipRequest = false)
        oldLink.setup.cancel()
        val newLink = FakeLink()
        newLink.setup.start(skipRequest = false)
        oldLink.fireTimeout()
        oldLink.setup.onMtuChanged(247, success = true)
        newLink.setup.onMtuChanged(247, success = true)
        assertEquals(listOf("requestMtu(247)"), oldLink.operations)
        assertTrue(oldLink.timeoutCancelled)
        assertEquals(listOf("requestMtu(247)", "discoverServices"), newLink.operations)
    }

    @Test
    fun repeatedStartDoesNotQueueAnotherMtuRequest() {
        val link = FakeLink()
        link.setup.start(skipRequest = false)
        link.setup.start(skipRequest = false)
        assertEquals(listOf("requestMtu(247)"), link.operations)
        assertEquals(1, link.scheduledTimeouts)
    }

    @Test
    fun callbacksAndStartAfterCancellationAreIgnored() {
        val link = FakeLink()
        link.setup.onMtuChanged(247, success = true)
        assertTrue(link.operations.isEmpty())
        link.setup.cancel()
        link.setup.start(skipRequest = false)
        link.setup.onMtuChanged(247, success = true)
        assertTrue(link.operations.isEmpty())
        assertNull(link.timeoutMs)
    }

    private class FakeLink(acceptRequest: Boolean = true, throwOnRequest: Boolean = false) {
        val operations = mutableListOf<String>()
        var timeoutMs: Long? = null
        var timeoutCancelled = false
        var scheduledTimeouts = 0
        private var timeout: (() -> Unit)? = null
        val setup = ControllerMtuNegotiation(
            requestMtu = { mtu ->
                operations.add("requestMtu($mtu)")
                if (throwOnRequest) throw IllegalStateException("GATT closed")
                acceptRequest
            },
            scheduleTimeout = { delayMs, action ->
                timeoutMs = delayMs
                timeout = action
                scheduledTimeouts++
                val cancellation: () -> Unit = { timeoutCancelled = true }
                cancellation
            },
            discoverServices = { operations.add("discoverServices") },
            onLog = {}
        )

        // Fire even cancelled work to check that a late event cannot advance a closed session.
        fun fireTimeout() = requireNotNull(timeout).invoke()
    }
}
