// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core

import com.zyfzsi.ninebotdash.core.ble.BLEDiscoveredDevice
import com.zyfzsi.ninebotdash.core.bms.AutoDetectBMSDriver
import com.zyfzsi.ninebotdash.core.bms.BMSDriverRegistry
import com.zyfzsi.ninebotdash.core.bms.BMSKind
import com.zyfzsi.ninebotdash.core.bms.BMSTelemetry
import com.zyfzsi.ninebotdash.core.bms.LSDMeterBMSDriver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Fixtures mirror the `LSD` wire contract recovered from the vendor `e管家` bundle
 * (`bluetooth/packet-parser.ts`, `utils/ble-packet-helper.ts`).
 *
 * 1:1 Kotlin port of `LSDMeterBMSDriverTests.swift`.
 */
class LSDMeterBMSDriverTest {

    private fun lsdFrame(
        opcode: Int,
        payload: ByteArray,
        src: Int = 0x0D,
        dst: Int = 0x0A,
        rw: Int = 0x00,
        corruptChecksum: Boolean = false
    ): ByteArray {
        val frame = ArrayList<Byte>(10 + payload.size + 4)
        frame.add(0x4C.toByte()); frame.add(0x53.toByte()); frame.add(0x44.toByte())
        frame.add(src.toByte()); frame.add(dst.toByte()); frame.add(rw.toByte())
        frame.add(((opcode shr 8) and 0xFF).toByte()); frame.add((opcode and 0xFF).toByte())
        frame.add(((payload.size shr 8) and 0xFF).toByte()); frame.add((payload.size and 0xFF).toByte())
        payload.forEach { frame.add(it) }
        var sum = 0
        frame.forEach { sum = (sum + (it.toInt() and 0xFF)) and 0xFFFF }
        if (corruptChecksum) sum = (sum + 1) and 0xFFFF
        frame.add(((sum shr 8) and 0xFF).toByte())
        frame.add((sum and 0xFF).toByte())
        frame.add(0x0D.toByte()); frame.add(0x0A.toByte())
        return frame.toByteArray()
    }

    private fun put16(bytes: ByteArray, offset: Int, value: Int) {
        bytes[offset] = ((value shr 8) and 0xFF).toByte()
        bytes[offset + 1] = (value and 0xFF).toByte()
    }

    private fun put32(bytes: ByteArray, offset: Int, value: Int) {
        bytes[offset] = ((value ushr 24) and 0xFF).toByte()
        bytes[offset + 1] = ((value ushr 16) and 0xFF).toByte()
        bytes[offset + 2] = ((value ushr 8) and 0xFF).toByte()
        bytes[offset + 3] = (value and 0xFF).toByte()
    }

    /** 104-byte BASIC (0x0000) payload using the offsets recovered from the vendor parser. */
    private fun basicPayload(
        millivolts: Int = 4820,
        milliamps: Int = -5500,
        soc: Int = 78,
        remainingTenthsAh: Int = 520,
        designRaw: Int = 2000,
        cycles: Int = 123,
        mosByte: Int = 0x03,
        protectBits: Int = 0,
        errorBits: Int = 0,
        balanceBits: Int = 0
    ): ByteArray {
        val payload = ByteArray(104)
        put16(payload, 0, millivolts)
        put32(payload, 2, milliamps)
        payload[11] = 0x40
        put16(payload, 12, mosByte)
        put16(payload, 14, 2981)   // ambient 25.0 °C
        put16(payload, 16, 3001)   // cell 27.0 °C
        put16(payload, 18, 3051)   // MOS 32.0 °C
        put16(payload, 20, 2951)   // PCB 22.0 °C
        put16(payload, 22, 0)
        put16(payload, 28, -265)
        payload[30] = soc.toByte()
        put32(payload, 31, remainingTenthsAh)
        put32(payload, 35, designRaw)
        put16(payload, 39, cycles)
        payload[41] = 98
        put32(payload, 42, protectBits)
        put32(payload, 46, errorBits)
        payload[50] = 2
        put32(payload, 51, balanceBits)
        payload[55] = 0
        put32(payload, 56, 0)
        put32(payload, 60, 0)
        put16(payload, 64, 2981)     // NTC1 25.0 °C
        put16(payload, 66, 0xFFFF)   // NTC2 unconnected
        put32(payload, 96, 0)
        return payload
    }

    private fun hex(bytes: ByteArray): String =
        bytes.joinToString("") { String.format("%02X", it.toInt() and 0xFF) }

    private fun driverWithHandshake(): Pair<LSDMeterBMSDriver, BMSTelemetry> {
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        return driver to BMSTelemetry()
    }

    // MARK: - Request frames

    @Test
    fun readFramesAreByteExactAgainstVendorHex() {
        assertEquals("4C53440A0D000000000000FA0D0A", hex(LSDMeterBMSDriver.basicCommand))
        assertEquals("4C53440A0D000001000000FB0D0A", hex(LSDMeterBMSDriver.cellCommand))
        assertEquals("4C53440A0D000003000000FD0D0A", hex(LSDMeterBMSDriver.versionCommand))
        assertEquals("4C53440A0D00000C000001060D0A", hex(LSDMeterBMSDriver.batteryStringNumCommand))
        assertEquals("4C53440A0D00000E000001080D0A", hex(LSDMeterBMSDriver.capacityInfoCommand))
    }

    @Test
    fun readOnlyWhitelistRejectsWriteFrames() {
        LSDMeterBMSDriver.allReadCommands.forEach {
            assertTrue(LSDMeterBMSDriver.isPermittedReadOnlyCommand(it))
        }
        val write = LSDMeterBMSDriver.basicCommand.copyOf()
        write[5] = 0x10
        assertFalse(LSDMeterBMSDriver.isPermittedReadOnlyCommand(write))
    }

    @Test
    fun handshakeSendsBasicQueryOnly() {
        val driver = LSDMeterBMSDriver()
        val frames = driver.initialHandshakeFrames()
        assertEquals(1, frames.size)
        assertTrue(frames[0].contentEquals(LSDMeterBMSDriver.basicCommand))
    }

    // MARK: - Decoding

    @Test
    fun basicRealtimeDecoding() {
        val (driver, tel0) = driverWithHandshake()
        val frame = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload())

        val (tel, result) = driver.ingestNotification(frame, tel0, 1_000L, 12.0)

        assertEquals(1, result.validFrames)
        assertTrue(result.telemetryUpdated)
        assertEquals(BMSKind.LSD, result.detectedKind)
        assertEquals(0, result.droppedBytes)

        assertEquals(48.2, tel.packVoltageVolts ?: 0.0, 0.0001)
        assertEquals(-5.5, tel.currentAmps ?: 0.0, 0.0001)
        assertEquals(78, tel.socPercent)
        // Capacity is deliberately absent from BASIC: it arrives via `0x000E` only.
        assertNull(tel.remainingCapacityAh)
        assertNull(tel.designCapacityAh)
        assertEquals(123, tel.cycleCount)
        assertEquals(true, tel.chargeMosfetOn)
        assertEquals(true, tel.dischargeMosfetOn)
        assertEquals(32.0, tel.mosfetTempC ?: 0.0, 0.0001)
        assertEquals(0L, tel.faultCode)

        // cell 27 °C, ambient 25 °C, PCB 22 °C, plus the single connected NTC (25 °C).
        assertEquals(4, tel.temperaturesC.size)
        assertTrue(tel.temperaturesC.any { kotlin.math.abs(it - 27.0) < 0.0001 })
        assertTrue(tel.temperaturesC.any { kotlin.math.abs(it - 22.0) < 0.0001 })
        assertNull(tel.faultSummary)

        // Discharging at 48.2 V / -5.5 A must report positive discharge power.
        assertEquals(48.2 * 5.5, tel.dischargePowerWatts ?: 0.0, 0.01)
    }

    @Test
    fun regenCurrentStaysSignedAndPowerFlips() {
        val (driver, tel0) = driverWithHandshake()
        val frame = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload(milliamps = 12_000))

        val (tel, _) = driver.ingestNotification(frame, tel0, 1_000L, 5.0)

        assertEquals(12.0, tel.currentAmps ?: 0.0, 0.0001)
        assertEquals(-48.2 * 12.0, tel.dischargePowerWatts ?: 0.0, 0.01)
    }

    @Test
    fun faultBitsAreSurfaced() {
        val (driver, tel0) = driverWithHandshake()
        val frame = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload(errorBits = 0x0104))

        val (tel, _) = driver.ingestNotification(frame, tel0, 1_000L, 5.0)

        assertEquals(0x0104L, tel.faultCode)
        assertNotNull(tel.faultSummary)
    }

    @Test
    fun cellFrameDecoding() {
        val driver = LSDMeterBMSDriver()
        val payload = ByteArray(32)
        for (i in 0 until 16) put16(payload, i * 2, 3300 + i)

        val (tel, result) = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_CELL, payload), BMSTelemetry(), 1_000L, 3.0
        )

        // CELL alone never counts as a live frame (keeps AutoDetect from locking on metadata).
        assertEquals(0, result.validFrames)
        assertEquals(16, tel.cellCount)
        assertEquals(16, tel.cellVoltagesVolts.size)
        assertEquals(3.300, tel.minCellVolts ?: 0.0, 0.0001)
        assertEquals(3.315, tel.maxCellVolts ?: 0.0, 0.0001)
        assertEquals(15, tel.deltaCellMillivolts)
    }

    @Test
    fun versionFrameDecoding() {
        val driver = LSDMeterBMSDriver()
        val payload = "V1.2.3".toByteArray(Charsets.UTF_8) + byteArrayOf(0x00)

        val (tel, _) = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_VERSION, payload), BMSTelemetry(), 1_000L, 3.0
        )

        assertEquals("V1.2.3", tel.firmwareVersion)
    }

    @Test
    fun stringCountFrameSeedsCellCount() {
        val driver = LSDMeterBMSDriver()

        val (tel, _) = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_BATTERY_STRING_NUM, byteArrayOf(16)),
            BMSTelemetry(), 1_000L, 3.0
        )

        assertEquals(16, tel.cellCount)
    }

    // MARK: - Robustness

    @Test
    fun fragmentedNotificationReassembles() {
        val (driver, tel0) = driverWithHandshake()
        val frame = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload())

        val (_, first) = driver.ingestNotification(frame.copyOfRange(0, 9), tel0, 1_000L, 1.0)
        assertEquals(0, first.validFrames)
        assertEquals(0, first.droppedBytes)

        val (tel, second) = driver.ingestNotification(
            frame.copyOfRange(9, frame.size), first.let { BMSTelemetry() }, 1_001L, 1.1
        )
        assertEquals(1, second.validFrames)
        assertEquals(78, tel.socPercent)
    }

    @Test
    fun corruptChecksumIsDroppedAndResyncs() {
        val (driver, tel0) = driverWithHandshake()
        val bad = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload(), corruptChecksum = true)
        val good = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload())

        // Stream continues after the corrupt frame, so the padded-layout candidate can be ruled out.
        val badWithTail = bad + byteArrayOf(0x11, 0x22, 0x33, 0x44)
        val (telAfterBad, badResult) = driver.ingestNotification(badWithTail, tel0, 1_000L, 1.0)
        assertEquals(0, badResult.validFrames)
        assertTrue(badResult.droppedBytes > 0)
        assertNull(telAfterBad.packVoltageVolts)

        val (tel, goodResult) = driver.ingestNotification(good, telAfterBad, 1_200L, 1.2)
        assertEquals(1, goodResult.validFrames)
        assertEquals(48.2, tel.packVoltageVolts ?: 0.0, 0.0001)
    }

    @Test
    fun appEchoFrameIsConsumedWithoutTelemetry() {
        val driver = LSDMeterBMSDriver()
        // Same bytes the app itself writes (src APP -> dst BMS); a peer must not feed these into telemetry.
        val echo = lsdFrame(LSDMeterBMSDriver.OP_BASIC, ByteArray(0), src = 0x0A, dst = 0x0D)

        val (tel, result) = driver.ingestNotification(echo, BMSTelemetry(), 1_000L, 1.0)

        assertEquals(0, result.validFrames)
        assertEquals(0, result.droppedBytes)
        assertNull(tel.packVoltageVolts)
    }

    @Test
    fun garbageBeforeMagicResyncs() {
        val (driver, tel0) = driverWithHandshake()
        val frame = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload())
        val noisy = byteArrayOf(0x00, 0x11, 0x22) + frame

        val (tel, result) = driver.ingestNotification(noisy, tel0, 1_000L, 1.0)

        assertEquals(1, result.validFrames)
        assertEquals(3, result.droppedBytes)
        assertEquals(78, tel.socPercent)
    }

    // MARK: - Discovery

    @Test
    fun nameMatchingAndConfidence() {
        assertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LM2209-1234"))
        assertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LM2375ABCD"))
        assertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("极核-LM2417"))
        assertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("BPT-METER"))
        // Real-world units advertise `LDEMO…` (e.g. `LDEMO200AC00000000`, 极核 AE5 meter, LDEMO series).
        assertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LDEMO200AC00000000"))
        assertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("ldemo200ac00000000"))
        assertFalse(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName(""))
        assertFalse(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LMA123"))
        assertFalse(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("EM2APP-01"))

        val named = BLEDiscoveredDevice(
            id = "lsd-1",
            name = "LM2209-1234",
            rssi = -55,
            advertisesNUS = false,
            advertisedServiceUUIDs = listOf("FF00")
        )
        assertTrue(LSDMeterBMSDriver().matchConfidence(named) >= 90)
        assertEquals(BMSKind.LSD, BMSDriverRegistry.inferKind(named)?.first)

        // A bare FFE0 advertisement must not be claimed by this driver.
        val anonymous = BLEDiscoveredDevice(
            id = "lsd-2",
            name = "Unknown",
            rssi = -70,
            advertisesNUS = false,
            advertisedServiceUUIDs = listOf("FFE0")
        )
        assertEquals(0, LSDMeterBMSDriver().matchConfidence(anonymous))
    }

    @Test
    fun profileCoversVendorBridges() {
        val profile = LSDMeterBMSDriver.BLE_PROFILE
        assertEquals("FF00", profile.preferredServiceUUIDs.first())
        assertTrue(profile.allCandidateServiceUUIDs.contains("FFE0"))
        assertTrue(profile.allCandidateServiceUUIDs.contains("FFF0"))
        assertTrue(profile.preferredNotifyUUIDs.contains("FF01"))
        assertTrue(profile.preferredNotifyUUIDs.contains("FFE1"))
        assertTrue(profile.preferredWriteUUIDs.contains("FF02"))
        assertTrue(profile.preferredWriteUUIDs.contains("FFE2"))
        assertFalse(profile.skipMtuRequest)
    }

    @Test
    fun autoDetectLocksOntoLSDRealtimeFrame() {
        val auto = AutoDetectBMSDriver()
        auto.onConnected("LDEMO200AC00000000", "FF00")
        val frame = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload())

        val (tel, result) = auto.ingestNotification(frame, BMSTelemetry(), 1_000L, 3.0)

        assertEquals(BMSKind.LSD, result.detectedKind)
        assertEquals(1, result.validFrames)
        assertEquals(48.2, tel.packVoltageVolts ?: 0.0, 0.0001)
    }

    @Test
    fun pollingCadenceSendsMetadataOnceAndPollsBasic() {
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        var tel = BMSTelemetry()
        tel = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload()), tel, 1_000L, 0.1
        ).first

        val sent = ArrayList<Int>()
        var now = 0.2
        while (now < 12.0) {
            for (frame in driver.nextPollFrames(now, 0.0, 0.1, null, 0.5)) {
                val op = ((frame[6].toInt() and 0xFF) shl 8) or (frame[7].toInt() and 0xFF)
                sent.add(op)
                val payload = when (op) {
                    LSDMeterBMSDriver.OP_VERSION -> "V9.9.9".toByteArray()
                    LSDMeterBMSDriver.OP_CELL -> byteArrayOf(0x0C, 0xE4.toByte(), 0x0C, 0xE4.toByte())
                    LSDMeterBMSDriver.OP_BATTERY_STRING_NUM -> byteArrayOf(16)
                    LSDMeterBMSDriver.OP_CAPACITY_INFO -> byteArrayOf(0x08, 0xFC.toByte(), 0x06, 0xEE.toByte())
                    else -> basicPayload()
                }
                tel = driver.ingestNotification(lsdFrame(op, payload), tel, 1_000L, now + 0.05).first
            }
            now += 0.25
        }

        assertTrue(sent.count { it == LSDMeterBMSDriver.OP_BASIC } > 3)
        assertTrue(sent.contains(LSDMeterBMSDriver.OP_CELL))
        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_VERSION })
        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_BATTERY_STRING_NUM })
        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_CAPACITY_INFO })
    }

    /** Replies may carry two extra bytes between checksum and trailer (vendor `Vu = 16`). */
    private fun paddedReply(frame: ByteArray): ByteArray {
        val out = ArrayList<Byte>(frame.size + 2)
        frame.forEachIndexed { index, b ->
            if (index == frame.size - 2) { out.add(0); out.add(0) }
            out.add(b)
        }
        return out.toByteArray()
    }

    @Test
    fun paddedReplyLayoutDecodesLikeVendorAssembler() {
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        val tel = driver.ingestNotification(
            paddedReply(lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload())),
            BMSTelemetry(),
            1_000L,
            3.5
        ).first

        assertEquals(48.2, tel.packVoltageVolts ?: 0.0, 0.0001)
    }

    @Test
    fun corruptFrameIsDroppedWithHexDiagnostics() {
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        val corrupt = lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload(), corruptChecksum = true) +
            byteArrayOf(0x11, 0x22, 0x33, 0x44)

        val (tel, result) = driver.ingestNotification(corrupt, BMSTelemetry(), 1_000L, 3.5)

        assertEquals(null, tel.packVoltageVolts)
        assertEquals(0, result.validFrames)
        assertTrue(result.droppedBytes > 0)
        assertTrue(result.diagnosticMessage?.contains("无法定界") == true)
    }

    @Test
    fun capacityInfoMatchesVendorScreen() {
        // Ground truth from the vendor app: 23 Ah pack, 17.74 Ah remaining.
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        val tel = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_CAPACITY_INFO, byteArrayOf(0x08, 0xFC.toByte(), 0x06, 0xEE.toByte())),
            BMSTelemetry(),
            1_000L,
            2.0
        ).first

        assertEquals(23.0, tel.designCapacityAh ?: 0.0, 0.0001)
        assertEquals(17.74, tel.remainingCapacityAh ?: 0.0, 0.0001)
    }

    @Test
    fun capacityInfoIgnoresShortOrZeroPayload() {
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        val short = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_CAPACITY_INFO, byteArrayOf(0x08, 0xFC.toByte())),
            BMSTelemetry(),
            1_000L,
            2.0
        ).first
        assertEquals(null, short.designCapacityAh)

        val zero = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_CAPACITY_INFO, byteArrayOf(0, 0, 0, 0)),
            BMSTelemetry(),
            1_000L,
            2.0
        ).first
        assertEquals(null, zero.designCapacityAh)
    }

    @Test
    fun metadataAndCellTimeoutNeverStarveBasicPolling() {
        val driver = LSDMeterBMSDriver()
        driver.initialHandshakeFrames()
        var tel = BMSTelemetry()
        tel = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload()), tel, 1_000L, 0.1
        ).first

        val sent = ArrayList<Int>()
        var lastValid = 0.1
        var now = 0.2
        while (now < 15.0) {
            for (frame in driver.nextPollFrames(now, 0.0, lastValid, null, 0.5)) {
                val op = ((frame[6].toInt() and 0xFF) shl 8) or (frame[7].toInt() and 0xFF)
                sent.add(op)
                // Simulate a pure coulomb meter that only replies to BASIC (never to VERSION/STRING/CAPACITY/CELL).
                if (op == LSDMeterBMSDriver.OP_BASIC) {
                    tel = driver.ingestNotification(
                        lsdFrame(op, basicPayload()), tel, 1_000L, now + 0.05
                    ).first
                    lastValid = now + 0.05
                }
            }
            now += 0.25
        }

        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_VERSION })
        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_BATTERY_STRING_NUM })
        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_CAPACITY_INFO })
        assertEquals(1, sent.count { it == LSDMeterBMSDriver.OP_CELL })
        assertTrue(sent.count { it == LSDMeterBMSDriver.OP_BASIC } > 4)
    }

    @Test
    fun chargingProtectBitDoesNotTriggerFaultSummary() {
        val (driver, tel0) = driverWithHandshake()
        val (chargingTel, _) = driver.ingestNotification(
            lsdFrame(LSDMeterBMSDriver.OP_BASIC, basicPayload(protectBits = LSDMeterBMSDriver.PROTECT_BIT_CHARGING)),
            tel0, 1_000L, 2.0
        )
        assertNull(chargingTel.faultSummary)

        val (alarmTel, _) = driver.ingestNotification(
            lsdFrame(
                LSDMeterBMSDriver.OP_BASIC,
                basicPayload(protectBits = LSDMeterBMSDriver.PROTECT_BIT_CHARGING or 0x0000_0004)
            ),
            chargingTel, 2_000L, 3.0
        )
        assertEquals("保护 0x00000004", alarmTel.faultSummary)
    }

    @Test
    fun vendorVu16LayoutChecksumAtTailVerifiesCleanly() {
        val (driver, tel0) = driverWithHandshake()
        val payload = basicPayload()
        val frame = ArrayList<Byte>(10 + payload.size + 6)
        frame.add(0x4C.toByte()); frame.add(0x53.toByte()); frame.add(0x44.toByte())
        frame.add(0x0D.toByte()); frame.add(0x0A.toByte()); frame.add(0x00.toByte())
        frame.add(0x00.toByte()); frame.add(0x00.toByte())
        frame.add(((payload.size shr 8) and 0xFF).toByte()); frame.add((payload.size and 0xFF).toByte())
        payload.forEach { frame.add(it) }
        var baseSum = 0
        frame.forEach { baseSum = (baseSum + (it.toInt() and 0xFF)) and 0xFFFF }
        // 2 extra non-zero bytes before the checksum, then sum16(0 until 10 + len) at candidate - 4, then CRLF.
        frame.add(0xAB.toByte()); frame.add(0xCD.toByte())
        frame.add(((baseSum shr 8) and 0xFF).toByte())
        frame.add((baseSum and 0xFF).toByte())
        frame.add(0x0D.toByte()); frame.add(0x0A.toByte())

        val (tel, result) = driver.ingestNotification(frame.toByteArray(), tel0, 1_000L, 2.0)
        assertEquals(1, result.validFrames)
        assertEquals(48.2, tel.packVoltageVolts ?: 0.0, 0.0001)
        assertNull(result.diagnosticMessage)
    }

    @Test
    fun autoDetectProfilePrefersFF00AndMtuForLSDDeviceName() {
        assertTrue(AutoDetectBMSDriver.BLE_PROFILE.nameHintPrefixes.contains("LDEMO"))
        val auto = AutoDetectBMSDriver()
        val profile = auto.bleProfileForDeviceNameHint("LDEMO200AC00000000")
        assertEquals("FF00", profile.preferredServiceUUIDs.first())
        assertEquals("FF01", profile.preferredNotifyUUIDs.first())
        assertEquals("FF02", profile.preferredWriteUUIDs.first())
        assertFalse(profile.skipMtuRequest)
    }
}
