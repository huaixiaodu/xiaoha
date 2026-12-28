// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core

import com.zyfzsi.ninebotdash.core.ble.BLEDiscoveredDevice
import com.zyfzsi.ninebotdash.core.ble.VehicleBLETelemetry
import com.zyfzsi.ninebotdash.core.controller.*
import com.zyfzsi.ninebotdash.core.telemetry.TelemetrySnapshot
import com.zyfzsi.ninebotdash.core.telemetry.TelemetrySource
import org.junit.Assert.*
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.CRC32
import kotlin.math.roundToInt

class BSTControllerDriverTest {
    private val config = ExternalControllerConfig(enabled = true, kind = ExternalControllerKind.BST, deviceNameHint = "BST-01B1")
    // Independently captured btsnoop_hci.log packet #7950, cross-checked against supplied video.
    private val goldenPayload = hex("b2 8d 93 01 3c 79 1e 44 1f f3 9c 42 82 d6 e7 40 44 fc b3 40 00 00 00 00 00 00 80 41 00 00 00 00 0a 37 a6 3f 00 00 00 00 00 00 01 00 c2 22 3c 42")
    private val golden = reply(goldenPayload)

    @Test
    fun capturedGoldenSampleDecodesAllConfirmedFieldsWithoutGuessingStates() {
        val old = ExternalControllerTelemetry(gear = 3, brakeActive = true, motorTempC = 90, faultFlags = 1, batteryPercent = 80, phaseCCurrentAmps = 40.0)
        val result = decode(BSTControllerDriver(), golden, old)
        assertEquals(1, result.validFrames)
        assertTrue(result.speedUpdated && result.telemetryUpdated)
        assertFalse(result.autoParamsUpdated)
        assertEquals(0, result.droppedBytes)
        val t = result.telemetry
        assertEquals(633.894287109375, t.motorRpm!!, 1e-6)
        assertEquals(634, t.rawRpm)
        assertEquals(47.03394317626953, t.speedKmh!!, 1e-6)
        assertEquals(78.47484588623047, t.packVoltageVolts!!, 1e-6)
        assertEquals(7.244935035705566, t.lineCurrentAmps!!, 1e-6)
        assertEquals(5.624544143676758, t.phaseACurrentAmps!!, 1e-6)
        assertEquals(16, t.controllerTempC)
        assertEquals(t.packVoltageVolts!! * t.lineCurrentAmps!!, t.powerWatts!!, 1e-6)
        assertEquals(t.powerWatts!!, t.peakPowerWatts, 0.0)
        assertEquals(0.0, t.peakRegenWatts, 0.0)
        assertNull(t.gear)
        assertNull(t.brakeActive)
        assertNull(t.faultFlags)
        assertNull(t.motorTempC)
        assertNull(t.batteryPercent)
        assertNull(t.phaseCCurrentAmps)
        assertEquals(1000L, t.lastSpeedUpdatedMs)
        assertEquals(1000L, t.lastUpdatedMs)
        assertEquals(10.0, t.lastSpeedUpdatedUptimeSec!!, 0.0)
        assertEquals(BSTBLEConstants.PROTOCOL_LABEL, t.detectedProtocolLabel)
        assertNotNull(result.diagnosticMessage)
    }

    @Test
    fun replays878CapturedSamplesAtTheirActualAttNotificationBoundaries() {
        val stream = javaClass.getResourceAsStream("/bst/realtime-capture.tsv")!!
        val rows = stream.bufferedReader().use { it.readLines().drop(1) }
        val driver = BSTControllerDriver()
        var telemetry = ExternalControllerTelemetry()
        var fragmentedSamples = 0
        rows.forEach { line ->
            val values = line.split('\t')
            val packet = values[0]
            val time = 10.0 + values[1].toDouble() / 1000.0
            val chunks = values[8].split('|').map(::hex)
            if (chunks.size > 1) fragmentedSamples++
            var count = 0
            chunks.forEachIndexed { index, chunk ->
                val result = driver.ingestNotification(chunk, telemetry, config, (time * 1000).toLong(), time)
                telemetry = result.telemetry
                count += result.validFrames
                assertEquals("packet $packet dropped bytes", 0, result.droppedBytes)
                assertEquals("packet $packet fragment $index", index == chunks.lastIndex, result.speedUpdated)
            }
            assertEquals("packet $packet", 1, count)
            val expected = values.slice(2..7).map(String::toDouble)
            assertEquals("RPM packet $packet", expected[0], telemetry.motorRpm!!, 1e-6)
            assertEquals("speed packet $packet", expected[1], telemetry.speedKmh!!, 1e-6)
            assertEquals("V packet $packet", expected[2], telemetry.packVoltageVolts!!, 1e-6)
            assertEquals("bus packet $packet", expected[3], telemetry.lineCurrentAmps!!, 1e-6)
            assertEquals("phase packet $packet", expected[4], telemetry.phaseACurrentAmps!!, 1e-6)
            assertEquals("MOS packet $packet", expected[5].roundToInt(), telemetry.controllerTempC)
        }
        assertEquals(878, rows.size)
        assertEquals(53, fragmentedSamples)
    }

    @Test
    fun capturedMtu23TruncationCannotProduceTelemetryButACompleteFrameRecovers() {
        val stream = javaClass.getResourceAsStream("/bst/mtu23-truncated-notifications.txt")!!
        val chunks = stream.bufferedReader().use { it.readLines() }
            .filter { it.isNotBlank() && !it.startsWith("#") }.map(::hex)
        assertEquals(12, chunks.size)
        val driver = BSTControllerDriver()
        var telemetry = ExternalControllerTelemetry()
        chunks.forEach { chunk ->
            assertEquals(20, chunk.size)
            val result = decode(driver, chunk, telemetry)
            telemetry = result.telemetry
            assertEquals(0, result.validFrames)
            assertFalse(result.speedUpdated)
            assertNull(telemetry.speedKmh)
            assertNull(telemetry.lastSpeedUpdatedUptimeSec)
        }
        val recovered = decode(driver, golden, telemetry)
        assertEquals(1, recovered.validFrames)
        assertTrue(recovered.speedUpdated)
        assertEquals(47.03394317626953, recovered.telemetry.speedKmh!!, 1e-6)
    }

    @Test
    fun arbitraryFragmentationCoalescingAndNonzeroPaddingDoNotChangeReadings() {
        val ack = reply(hex("a5 19 00"), family = 0x70, padding = 0xA7)
        assertTrue(BSTChecksum.isValidReply(ack))
        for (split in 1 until golden.size) {
            val driver = BSTControllerDriver()
            val first = decode(driver, golden.copyOfRange(0, split))
            assertEquals(0, first.validFrames)
            assertNull(first.telemetry.speedKmh)
            val second = decode(driver, golden.copyOfRange(split, golden.size), first.telemetry)
            assertEquals("split $split", 1, second.validFrames)
            assertEquals(47.03394317626953, second.telemetry.speedKmh!!, 1e-6)
        }
        val accumulator = BSTFrameAccumulator()
        val combined = accumulator.feed(ack + golden + golden)
        assertEquals(3, combined.frames.size)
        assertEquals(0, combined.droppedBytes)
        val driver = BSTControllerDriver()
        var t = ExternalControllerTelemetry()
        var count = 0
        golden.forEach { byte ->
            val result = decode(driver, byteArrayOf(byte), t)
            count += result.validFrames
            t = result.telemetry
        }
        assertEquals(1, count)
        assertEquals(47.03394317626953, t.speedKmh!!, 1e-6)
    }

    @Test
    fun garbageBadOuterChecksumAndOverflowResynchronizeToGoodFrames() {
        val bad = golden.copyOf().apply { this[lastIndex] = (last().toInt() xor 1).toByte() }
        val garbage = byteArrayOf(0, 0x55, 0x70, 0x04, 0x55, 0xFF.toByte(), 0, 0, 0)
        val accumulator = BSTFrameAccumulator()
        val fed = accumulator.feed(garbage + bad + golden)
        assertEquals(1, fed.frames.size)
        assertArrayEquals(golden, fed.frames.single())
        assertEquals(garbage.size + bad.size, fed.droppedBytes)
        val overflow = BSTFrameAccumulator(maxBufferBytes = 1).feed(ByteArray(5000) + golden)
        assertEquals(1, overflow.frames.size)
        assertEquals(5000, overflow.droppedBytes)
        assertFalse(BSTChecksum.isValidReply(byteArrayOf(0x55)))
        assertFalse(BSTChecksum.isReplyHeader(golden, -1))
        assertFalse(BSTChecksum.isValidReply(golden + 0))
        assertTrue(accumulator.feed(byteArrayOf()).frames.isEmpty())
    }

    @Test
    fun innerCrcErrorsAreRejectedEvenWithAValidOuterChecksum() {
        val payload = goldenPayload.copyOf().apply { this[12] = (this[12].toInt() xor 1).toByte() }
        val bad = reply(payload)
        assertTrue(BSTChecksum.isValidReply(bad))
        assertFalse(BSTChecksum.isValidRealtimePayload(payload))
        assertFalse(BSTChecksum.isValidRealtimePayload(byteArrayOf()))
        val driver = BSTControllerDriver()
        val good = decode(driver, golden).telemetry
        val rejected = decode(driver, bad, good, time = 20.0)
        assertEquals(good, rejected.telemetry)
        assertEquals(0, rejected.validFrames)
        assertEquals(bad.size, rejected.droppedBytes)
        assertFalse(rejected.speedUpdated || rejected.telemetryUpdated)
        assertTrue(decode(driver, golden, good).telemetryUpdated)
    }

    @Test
    fun handshakeMetadataAndOtherReplyTypesDoNotRefreshTelemetry() {
        val driver = BSTControllerDriver()
        val ack = reply(hex("a5 19 00"), family = 0x70, padding = 0x42)
        val accepted = decode(driver, ack)
        assertEquals(1, accepted.validFrames)
        assertFalse(accepted.speedUpdated || accepted.telemetryUpdated)
        assertNull(accepted.telemetry.lastUpdatedMs)
        assertNotNull(accepted.diagnosticMessage)
        assertNull(decode(driver, ack).diagnosticMessage)
        for (frame in listOf(reply(hex("a5 18 00"), family = 0x70), reply(ByteArray(12)), reply(goldenPayload, kind = 3))) {
            val result = decode(driver, frame)
            assertFalse(result.speedUpdated || result.telemetryUpdated)
            assertNull(result.telemetry.speedKmh)
        }
    }

    @Test
    fun invalidNumbersDoNotStampPreviousDataAsFresh() {
        val cases = listOf(4 to Float.NaN, 8 to Float.POSITIVE_INFINITY, 12 to Float.NEGATIVE_INFINITY,
            16 to 4000f, 24 to 221f, 44 to -1f, 4 to 25001f, 44 to 351f, 8 to 9f, 8 to 321f,
            12 to 1501f, 12 to -1501f, 24 to -51f)
        for ((offset, value) in cases) {
            val driver = BSTControllerDriver()
            val old = decode(driver, golden).telemetry
            val frame = modifiedPayload { putFloat(offset, value) }
            val result = decode(driver, frame, old, time = 20.0)
            assertEquals("offset $offset value $value", old, result.telemetry)
            assertFalse(result.speedUpdated || result.telemetryUpdated)
            assertEquals(0, result.validFrames)
        }
    }

    @Test
    fun tinyFloatResidualsAreZeroAndUnknownStateWordsStayUnknown() {
        val standstill = modifiedPayload {
            putInt(4, 30)
            putInt(44, 2)
            putInt(20, 123)
            putInt(28, 0xFFFF)
            putInt(36, 1)
            putInt(40, 3)
        }
        val t = decode(BSTControllerDriver(), standstill).telemetry
        assertEquals(0.0, t.speedKmh!!, 0.0)
        assertEquals(0.0, t.motorRpm!!, 0.0)
        assertEquals(0, t.rawRpm)
        assertNull(t.gear)
        assertNull(t.brakeActive)
        assertNull(t.faultFlags)
        assertNull(t.motorTempC)
    }

    @Test
    fun syntheticNegativeBusCurrentKeepsSignedPowerAndRegenPeak() {
        // Synthetic coverage only: captured dataset does not establish regen polarity.
        val driver = BSTControllerDriver()
        val positive = decode(driver, golden).telemetry
        val negative = modifiedPayload { putFloat(12, -12.5f); putFloat(16, -20f) }
        val t = decode(driver, negative, positive).telemetry
        assertEquals(-12.5, t.lineCurrentAmps!!, 0.0)
        assertEquals(20.0, t.phaseACurrentAmps!!, 0.0)
        assertEquals(t.packVoltageVolts!! * -12.5, t.powerWatts!!, 1e-6)
        assertEquals(t.powerWatts!!, t.peakRegenWatts, 0.0)
        assertEquals(positive.peakPowerWatts, t.peakPowerWatts, 0.0)
    }

    @Test
    fun directSpeedIgnoresWheelGeometryAndCalibrationNeverCompounds() {
        val driver = BSTControllerDriver()
        val oddGeometry = config.copy(wheelCircumferenceMeters = 3.0, motorPolePairs = 1, gearRatio = 20.0, speedCalibrationFactor = 1.1)
        var t = decode(driver, golden, cfg = oddGeometry).telemetry
        val rawSpeed = 47.03394317626953
        assertEquals(rawSpeed * 1.1, t.speedKmh!!, 1e-6)
        repeat(4) { t = driver.recomputeDerivedMetrics(t, oddGeometry) }
        assertEquals(rawSpeed * 1.1, t.speedKmh!!, 1e-6)
        assertEquals(633.894287109375, t.motorRpm!!, 1e-6)
        t = driver.recomputeDerivedMetrics(t, config)
        assertEquals(rawSpeed, t.speedKmh!!, 1e-6)
        assertEquals(rawSpeed, driver.recomputeDerivedMetrics(t, config.copy(speedCalibrationFactor = Double.NaN)).speedKmh!!, 1e-6)
        assertEquals(rawSpeed * 1.3, driver.recomputeDerivedMetrics(t, config.copy(speedCalibrationFactor = 3.0)).speedKmh!!, 1e-6)
        assertEquals(rawSpeed * 0.7, driver.recomputeDerivedMetrics(t, config.copy(speedCalibrationFactor = 0.0)).speedKmh!!, 1e-6)
        val cleared = driver.recomputeDerivedMetrics(t.clearLiveReadings(), oddGeometry)
        assertNull(cleared.speedKmh)
        assertNull(cleared.powerWatts)
        driver.reset()
        assertEquals(t, driver.recomputeDerivedMetrics(t, oddGeometry))
    }

    @Test
    fun startupAndPollingOnlyEmitTheTwoObservedReadCommands() {
        val driver = BSTControllerDriver()
        val initial = driver.initialReadOnlyFrames(config)
        assertArrayEquals(hex("55 70 06 00 00 00 08 15 19 00 00 00 00 00 00 01"), initial[0].data)
        assertArrayEquals(hex("55 70 06 00 00 00 08 40 01 00 00 00 00 00 00 14"), initial[1].data)
        assertEquals(200, initial[0].delayAfterMs)
        for (frame in initial) assertEquals(frame.data.last().toInt() and 0xFF, BSTChecksum.sum8(frame.data, frame.data.size - 1))
        val mutable = BSTBLEConstants.READ_REALTIME_PACKET
        mutable[7] = 0
        assertEquals(0x40, BSTBLEConstants.READ_REALTIME_PACKET[7].toInt())
        decode(driver, golden)
        var lastWrite = 10.2
        var reads = 0
        for (tick in 1..20) {
            val now = 10.2 + tick * 0.05
            val plan = driver.nextReadOnlyFrames(now, 10.0, 10.0, lastWrite, ExternalControllerTelemetry(), config)
            if (plan.frames.isNotEmpty()) {
                assertEquals(1, plan.frames.size)
                assertArrayEquals(BSTBLEConstants.READ_REALTIME_PACKET, plan.frames.single().data)
                lastWrite = now
                reads++
            }
        }
        assertEquals(5, reads)
        assertFalse(driver.supportsWriteModeAutoFlip)
        assertNull(driver.makeReadOnlyKeepaliveIfNeeded(10.1, 10.0, null, null))
    }

    @Test
    fun missingTelemetryRetriesHandshakeOnlyOnceAndResetAllowsNewSession() {
        val driver = BSTControllerDriver()
        val ack = reply(hex("a5 19 00"), family = 0x70)
        decode(driver, ack)
        val retry = driver.nextReadOnlyFrames(12.0, 10.0, null, 11.7, ExternalControllerTelemetry(), config)
        assertEquals(2, retry.frames.size)
        assertArrayEquals(BSTBLEConstants.HANDSHAKE_PACKET, retry.frames.first().data)
        assertNotNull(retry.diagnosticMessage)
        assertEquals(1, driver.nextReadOnlyFrames(14.0, 10.0, null, 13.7, ExternalControllerTelemetry(), config).frames.size)
        driver.reset()
        assertEquals(2, driver.nextReadOnlyFrames(12.0, 10.0, null, 11.7, ExternalControllerTelemetry(), config).frames.size)
        driver.reset()
        decode(driver, golden)
        assertEquals(1, driver.nextReadOnlyFrames(12.0, 10.0, 10.0, 11.7, ExternalControllerTelemetry(), config).frames.size)
        driver.reset()
        decode(driver, golden.copyOfRange(0, 20))
        driver.reset()
        assertFalse(decode(driver, golden.copyOfRange(20, golden.size)).speedUpdated)
        assertTrue(decode(driver, golden).speedUpdated)
    }

    @Test
    fun registryAndBleProfileKeepBstSeparateFromSpdAndGenericUart() {
        fun device(name: String, services: List<String> = emptyList(), placeholder: Boolean = false, nus: Boolean = false) =
            BLEDiscoveredDevice("test", name, -50, nus, advertisedServiceUUIDs = services,
                nameSource = if (placeholder) BLEDiscoveredDevice.NameSource.PLACEHOLDER else BLEDiscoveredDevice.NameSource.ADVERTISED)
        for (name in listOf("BST-01B1", " bst_01b1 ", "蓝石控制器")) {
            assertEquals(ExternalControllerKind.BST, ExternalControllerRegistry.matchedKind(device(name)))
        }
        val serviceOnly = device("未命名", listOf(BSTBLEConstants.PRIMARY_SERVICE_UUID.lowercase()), placeholder = true)
        assertEquals(ExternalControllerKind.BST, ExternalControllerRegistry.matchedKind(serviceOnly))
        assertNull(ExternalControllerRegistry.matchedKind(device("BST-01B1", placeholder = true)))
        assertFalse(BSTControllerDriver().matchesDiscoveredDevice(device("Headphones", listOf("FFE0"))))
        assertFalse(BSTControllerDriver().matchesDiscoveredDevice(device("BST-01B1", nus = true)))
        assertEquals(ExternalControllerKind.SPD, ExternalControllerRegistry.matchedKind(device("SPD-72100", listOf("F1F0"))))
        assertEquals(ExternalControllerKind.BST, ExternalControllerRegistry.selectionKind(serviceOnly, ExternalControllerKind.SPD))
        assertEquals("蓝石控制器", ExternalControllerRegistry.scannerBadgeText(serviceOnly))
        assertEquals(ExternalControllerKind.BST, ExternalControllerKind.fromRaw("bst"))
        assertTrue(ExternalControllerRegistry.makeDriver(ExternalControllerKind.BST) is BSTControllerDriver)
        assertTrue(ExternalControllerRegistry.makeDriver(ExternalControllerKind.SPD) is SPDControllerDriver)
        val profile = ExternalControllerRegistry.profile(ExternalControllerKind.BST)
        assertEquals(listOf(BSTBLEConstants.PRIMARY_SERVICE_UUID), profile.allCandidateServiceUUIDs)
        assertEquals(listOf(BSTBLEConstants.PRIMARY_WRITE_UUID), profile.preferredWriteUUIDs)
        assertEquals(listOf(BSTBLEConstants.PRIMARY_NOTIFY_UUID), profile.preferredNotifyUUIDs)
        assertFalse(profile.allowAnyNotifyCharacteristicFallback || profile.allowAnyWriteCharacteristicFallback)
        assertFalse(profile.skipMtuRequest || profile.usesRandomAddressPerBoot)
        assertNull(profile.preSubscribeAuxiliaryPayload)
        assertTrue(ExternalControllerRegistry.allCandidateServiceUUIDs.contains(BSTBLEConstants.PRIMARY_SERVICE_UUID))
        assertFalse(ExternalControllerKind.BST.usesWheelGeometryForSpeed)
        assertTrue(ExternalControllerKind.SPD.usesWheelGeometryForSpeed)
        assertTrue(ExternalControllerRegistry.profile(ExternalControllerKind.SPD).allowAnyWriteCharacteristicFallback)
    }

    @Test
    fun clientUsesSharedLifecycleAndDoesNotMakeHandshakeAReading() {
        val transport = MockControllerBLETransport()
        val clock = AtomicReference(100.0)
        val client = ExternalControllerBLEClient(transport, clockSec = { clock.get() })
        try {
            client.connect(config)
            flush(client)
            assertTrue(client.state.isConnected)
            assertArrayEquals(BSTBLEConstants.HANDSHAKE_PACKET, transport.writtenFrames.first())
            transport.simulateNotification(reply(hex("a5 19 00"), family = 0x70))
            flush(client)
            assertEquals(1L, client.frameStats.first)
            assertNull(client.telemetry.speedKmh)
            transport.simulateNotification(golden.copyOfRange(0, 20))
            flush(client)
            assertNull(client.telemetry.speedKmh)
            transport.simulateNotification(golden.copyOfRange(20, golden.size))
            flush(client)
            assertEquals(47.03394317626953, client.telemetry.speedKmh!!, 1e-6)
            client.updateConfig(config.copy(preferredDeviceID = transport.simulatedDeviceID, speedCalibrationFactor = 1.1))
            flush(client)
            assertEquals(47.03394317626953 * 1.1, client.telemetry.speedKmh!!, 1e-6)
            assertEquals(1, transport.connectCount)
            val oldToken = transport.lastAttemptToken
            client.disconnect()
            flush(client)
            assertNull(client.telemetry.speedKmh)
            client.connect(config)
            flush(client)
            assertEquals(2, transport.connectCount)
            transport.onNotification?.invoke(oldToken, golden)
            flush(client)
            assertNull(client.telemetry.speedKmh)
            transport.simulateNotification(golden)
            flush(client)
            assertEquals(47.03394317626953, client.telemetry.speedKmh!!, 1e-6)
            assertTrue(transport.writtenFrames.all { it.contentEquals(BSTBLEConstants.HANDSHAKE_PACKET) || it.contentEquals(BSTBLEConstants.READ_REALTIME_PACKET) })
            assertTrue(transport.writtenPreferWithResponseModes.all { !it })
        } finally {
            client.shutdown()
        }
    }

    @Test
    fun staleControllerSpeedFallsBackThroughExistingTelemetryArbiter() {
        val telemetry = decode(BSTControllerDriver(), golden).telemetry
        fun merge(now: Double) = TelemetrySourceArbiter.merge(
            baseGpsSnapshot = TelemetrySnapshot(speedKmh = 22.0), nowUptimeSec = now,
            preferNinebotBLE = false, ninebotConnected = false, ninebotTelemetry = VehicleBLETelemetry(), ninebotSpeedHz = 0.0,
            controllerEnabled = true, useControllerSpeed = true, controllerConnected = true,
            controllerTelemetry = telemetry, controllerSpeedHz = 5.0, speedHistory = mutableListOf(), lastHistoryUptimeSec = 0.0
        )
        val fresh = merge(10.5)
        assertEquals(TelemetrySource.EXTERNAL_CONTROLLER, fresh.snapshot.telemetrySource)
        assertEquals(telemetry.speedKmh!!, fresh.snapshot.speedKmh, 1e-6)
        assertEquals(telemetry.powerWatts, fresh.snapshot.vehiclePowerWatts)
        assertTrue(fresh.controllerOwnsSpeedAndPower)
        val stale = merge(16.1)
        assertFalse(stale.controllerOwnsSpeedAndPower)
        assertEquals(22.0, stale.snapshot.speedKmh, 0.0)
    }

    @Test
    fun unexpectedDisconnectAutomaticallyReconnectsAndClearsOldLiveValues() {
        val transport = MockControllerBLETransport()
        val reconnect = CountDownLatch(1)
        val client = ExternalControllerBLEClient(transport, timing = ExternalControllerBLEClient.TimingConfig(
            reconnectBaseDelaySec = 0.05, reconnectMaxDelaySec = 0.05
        ))
        client.onConnectedDeviceUpdated = { _, _ -> if (transport.connectCount == 2) reconnect.countDown() }
        try {
            client.connect(config)
            flush(client)
            transport.simulateNotification(golden)
            flush(client)
            assertNotNull(client.telemetry.speedKmh)
            transport.simulateUnexpectedDisconnect()
            flush(client)
            assertNull(client.telemetry.speedKmh)
            assertNull(client.telemetry.packVoltageVolts)
            assertTrue(reconnect.await(2, TimeUnit.SECONDS))
            flush(client)
            assertTrue(client.state.isConnected)
            assertEquals(2, transport.connectCount)
            assertEquals(2, transport.writtenFrames.count { it.contentEquals(BSTBLEConstants.HANDSHAKE_PACKET) })
            assertNull(client.telemetry.speedKmh)
            transport.simulateNotification(golden)
            flush(client)
            assertEquals(47.03394317626953, client.telemetry.speedKmh!!, 1e-6)
        } finally {
            client.shutdown()
        }
    }

    @Test
    fun ackOnlySilentControllerIsDisconnectedBySharedWatchdog() {
        val transport = MockControllerBLETransport()
        val clock = AtomicReference(100.0)
        val reconnect = CountDownLatch(1)
        val client = ExternalControllerBLEClient(transport, timing = ExternalControllerBLEClient.TimingConfig(
            staleFrameTimeoutSec = 0.5, watchdogTickSec = 0.02,
            reconnectBaseDelaySec = 10.0, reconnectMaxDelaySec = 10.0
        ), clockSec = { clock.get() })
        client.onStateChanged = { if (it is ExternalControllerConnectionState.Reconnecting) reconnect.countDown() }
        try {
            client.connect(config)
            flush(client)
            transport.simulateNotification(reply(hex("a5 19 00"), family = 0x70))
            flush(client)
            assertEquals(1L, client.frameStats.first)
            assertNull(client.telemetry.speedKmh)
            clock.set(101.0)
            assertTrue(reconnect.await(2, TimeUnit.SECONDS))
            assertTrue(client.state is ExternalControllerConnectionState.Reconnecting)
            assertTrue(transport.disconnectCount >= 1)
            assertTrue(transport.writtenPreferWithResponseModes.all { !it })
        } finally {
            client.shutdown()
        }
    }

    private fun decode(driver: BSTControllerDriver, frame: ByteArray, current: ExternalControllerTelemetry = ExternalControllerTelemetry(), cfg: ExternalControllerConfig = config, time: Double = 10.0) =
        driver.ingestNotification(frame, current, cfg, 1000L, time)

    private fun modifiedPayload(update: ByteBuffer.() -> Unit): ByteArray {
        val bytes = goldenPayload.copyOf()
        ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).apply(update)
        val crc = CRC32().apply { update(bytes, 4, 44) }.value.toInt()
        ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).putInt(0, crc)
        return reply(bytes)
    }

    private fun reply(payload: ByteArray, family: Int = 0xE0, kind: Int = 2, padding: Int = 0): ByteArray {
        val body = byteArrayOf(0x55, family.toByte(), kind.toByte(), 0, 0, 0, payload.size.toByte()) +
            payload + ByteArray((8 - payload.size).coerceAtLeast(0)) { padding.toByte() }
        return body + (body.sumOf { it.toInt() and 0xFF } and 0xFF).toByte()
    }

    private fun hex(value: String): ByteArray = value.filterNot(Char::isWhitespace).chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    private fun flush(client: ExternalControllerBLEClient) { client.syncBarrier(); client.syncBarrier() }
}
