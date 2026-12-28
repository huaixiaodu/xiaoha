// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
// Added 2026-12-11: independent, capture-backed BST-01B1 read-only telemetry driver.

package com.zyfzsi.ninebotdash.core.controller

import com.zyfzsi.ninebotdash.core.ble.BLEDiscoveredDevice
import java.util.zip.CRC32
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** BlueStone/蓝石 BST protocol. UUIDs and read commands come from BST-01B1 captures. */
object BSTBLEConstants {
    const val PRIMARY_SERVICE_UUID = "00002760-08C2-11E1-9073-0E8AC72E1001"
    const val PRIMARY_WRITE_UUID = "00002760-08C2-11E1-9073-0E8AC72E0001"
    const val PRIMARY_NOTIFY_UUID = "00002760-08C2-11E1-9073-0E8AC72E0002"
    const val FRAME_HEAD = 0x55
    const val REALTIME_PAYLOAD_BYTES = 48
    const val POLL_INTERVAL_SEC = 0.20
    const val HANDSHAKE_RETRY_SEC = 2.0
    const val PROTOCOL_LABEL = "蓝石控制器(SUM8/CRC32)"

    // The only commands emitted: observed session handshake and realtime read.
    val HANDSHAKE_PACKET: ByteArray
        get() = byteArrayOf(0x55, 0x70, 0x06, 0, 0, 0, 8, 0x15, 0x19, 0, 0, 0, 0, 0, 0, 1)
    val READ_REALTIME_PACKET: ByteArray
        get() = byteArrayOf(0x55, 0x70, 0x06, 0, 0, 0, 8, 0x40, 1, 0, 0, 0, 0, 0, 0, 0x14)
}

/** Outer SUM8 includes padding; the first realtime word is CRC32 of the other 44 bytes. */
object BSTChecksum {
    fun sum8(bytes: ByteArray, length: Int = bytes.size): Int {
        var sum = 0
        for (i in 0 until length.coerceIn(0, bytes.size)) sum += bytes[i].toInt() and 0xFF
        return sum and 0xFF
    }

    fun isReplyHeader(bytes: ByteArray, offset: Int = 0): Boolean {
        if (offset < 0 || bytes.size - offset < 7) return false
        val family = bytes[offset + 1].toInt() and 0xFF
        val kind = bytes[offset + 2].toInt() and 0xFF
        return (bytes[offset].toInt() and 0xFF) == BSTBLEConstants.FRAME_HEAD &&
            ((family == 0x70 && kind == 0x02) || (family == 0xE0 && kind in 2..3)) &&
            bytes[offset + 3] == 0.toByte() && bytes[offset + 4] == 0.toByte() &&
            bytes[offset + 5] == 0.toByte()
    }

    fun isValidReply(frame: ByteArray): Boolean {
        if (!isReplyHeader(frame)) return false
        val length = frame[6].toInt() and 0xFF
        return frame.size == 8 + max(8, length) &&
            sum8(frame, frame.size - 1) == (frame.last().toInt() and 0xFF)
    }

    fun isValidRealtimePayload(payload: ByteArray): Boolean {
        if (payload.size != BSTBLEConstants.REALTIME_PAYLOAD_BYTES) return false
        val crc = CRC32().apply { update(payload, 4, payload.size - 4) }.value
        return crc == u32LE(payload, 0)
    }

    internal fun u32LE(bytes: ByteArray, offset: Int): Long =
        (bytes[offset].toLong() and 0xFF) or
            ((bytes[offset + 1].toLong() and 0xFF) shl 8) or
            ((bytes[offset + 2].toLong() and 0xFF) shl 16) or
            ((bytes[offset + 3].toLong() and 0xFF) shl 24)
}

/** Bounded stream parser; neither an ATT notification nor its size is a frame boundary. */
class BSTFrameAccumulator(maxBufferBytes: Int = 2048) {
    data class FeedResult(val frames: List<ByteArray>, val droppedBytes: Int)

    private val capacity = max(263, maxBufferBytes)
    private var buffer = ByteArray(0)

    fun reset() {
        buffer = ByteArray(0)
    }

    fun feed(chunk: ByteArray): FeedResult {
        if (chunk.isEmpty()) return FeedResult(emptyList(), 0)
        val merged = buffer + chunk
        var dropped = max(0, merged.size - capacity)
        buffer = if (dropped > 0) merged.copyOfRange(dropped, merged.size) else merged
        val frames = ArrayList<ByteArray>()
        var position = 0
        while (position < buffer.size) {
            if ((buffer[position].toInt() and 0xFF) != BSTBLEConstants.FRAME_HEAD) {
                position += 1
                dropped += 1
                continue
            }
            if (buffer.size - position < 7) break
            if (!BSTChecksum.isReplyHeader(buffer, position)) {
                position += 1
                dropped += 1
                continue
            }
            val size = 8 + max(8, buffer[position + 6].toInt() and 0xFF)
            if (buffer.size - position < size) break
            val frame = buffer.copyOfRange(position, position + size)
            if (BSTChecksum.isValidReply(frame)) {
                frames.add(frame)
                position += size
            } else {
                position += 1
                dropped += 1
            }
        }
        buffer = buffer.copyOfRange(position, buffer.size)
        return FeedResult(frames, dropped)
    }
}

/**
 * Independent BST driver implementing the same protocol/lifecycle boundary as the other drivers.
 * Only six captured telemetry fields are decoded. No settings, self-learning or flash writes.
 * See docs/BST_CONTROLLER_DRIVER.md for evidence, offsets and unsupported state fields.
 */
class BSTControllerDriver : ExternalControllerDriver {
    companion object {
        val BLE_PROFILE = ControllerBLEProfile(
            preferredServiceUUIDs = listOf(BSTBLEConstants.PRIMARY_SERVICE_UUID),
            preferredNotifyUUIDs = listOf(BSTBLEConstants.PRIMARY_NOTIFY_UUID),
            preferredWriteUUIDs = listOf(BSTBLEConstants.PRIMARY_WRITE_UUID),
            nameHintPrefixes = listOf("BST-", "BST_", "蓝石"),
            skipMtuRequest = false,
            usesRandomAddressPerBoot = false,
            allowAnyNotifyCharacteristicFallback = false,
            allowAnyWriteCharacteristicFallback = false
        )
        private val NAME_PATTERN = Regex("^BST[-_][A-Z0-9]+$", RegexOption.IGNORE_CASE)
    }

    override val kind: ExternalControllerKind = ExternalControllerKind.BST
    override val bleProfile: ControllerBLEProfile = BLE_PROFILE
    override val preferredTickIntervalSec: Double = 0.05
    override val extraHandshakeGraceSec: Double = 2.0
    // The observed command characteristic supports Write Without Response only.
    override val supportsWriteModeAutoFlip: Boolean = false

    private val accumulator = BSTFrameAccumulator()
    private var lastControllerSpeedKmh: Double? = null
    private var receivedRealtime = false
    private var handshakeRetried = false
    private var handshakeAckLogged = false
    private var protocolLogged = false

    override fun reset() {
        accumulator.reset()
        lastControllerSpeedKmh = null
        receivedRealtime = false
        handshakeRetried = false
        handshakeAckLogged = false
        protocolLogged = false
    }

    override fun matchesDiscoveredDevice(device: BLEDiscoveredDevice): Boolean {
        if (device.isNinebotCandidate) return false
        if (device.advertisedServiceUUIDs.any {
                it.equals(BSTBLEConstants.PRIMARY_SERVICE_UUID, ignoreCase = true)
            }) return true
        if (device.nameSource == BLEDiscoveredDevice.NameSource.PLACEHOLDER) return false
        val name = device.name.trim()
        return NAME_PATTERN.matches(name) || name.startsWith("蓝石")
    }

    override fun initialReadOnlyFrames(config: ExternalControllerConfig): List<ControllerOutboundFrame> =
        listOf(
            ControllerOutboundFrame(BSTBLEConstants.HANDSHAKE_PACKET, delayAfterMs = 200),
            ControllerOutboundFrame(BSTBLEConstants.READ_REALTIME_PACKET)
        )

    override fun makeReadOnlyKeepaliveIfNeeded(
        uptimeSec: Double,
        connectedAtUptimeSec: Double,
        lastValidFrameUptimeSec: Double?,
        lastKeepaliveUptimeSec: Double?
    ): ByteArray? {
        val reference = lastKeepaliveUptimeSec ?: connectedAtUptimeSec
        if (uptimeSec - reference < BSTBLEConstants.POLL_INTERVAL_SEC - 0.005) return null
        return BSTBLEConstants.READ_REALTIME_PACKET
    }

    override fun nextReadOnlyFrames(
        uptimeSec: Double,
        connectedAtUptimeSec: Double,
        lastValidFrameUptimeSec: Double?,
        lastWriteUptimeSec: Double?,
        currentTelemetry: ExternalControllerTelemetry,
        config: ExternalControllerConfig
    ): ControllerTickPlan {
        val poll = makeReadOnlyKeepaliveIfNeeded(
            uptimeSec, connectedAtUptimeSec, lastValidFrameUptimeSec, lastWriteUptimeSec
        ) ?: return ControllerTickPlan.NONE
        if (!receivedRealtime && !handshakeRetried &&
            uptimeSec - connectedAtUptimeSec >= BSTBLEConstants.HANDSHAKE_RETRY_SEC
        ) {
            handshakeRetried = true
            return ControllerTickPlan(
                frames = initialReadOnlyFrames(config),
                diagnosticMessage = "蓝石暂未收到实时数据，重试握手与只读轮询…"
            )
        }
        return ControllerTickPlan(frames = listOf(ControllerOutboundFrame(poll)))
    }

    override fun recomputeDerivedMetrics(
        current: ExternalControllerTelemetry,
        config: ExternalControllerConfig
    ): ExternalControllerTelemetry {
        var next = current
        // Always calibrate the original controller speed; never compound previous calibration,
        // recalculate it from rounded RPM, or resurrect readings cleared by the shared client.
        if (current.speedKmh != null) {
            lastControllerSpeedKmh?.let { next = next.copy(speedKmh = it * calibration(config)) }
        }
        val volts = next.packVoltageVolts
        val amps = next.lineCurrentAmps
        if (volts != null && amps != null) {
            val watts = volts * amps
            next = next.copy(
                powerWatts = watts,
                peakPowerWatts = max(next.peakPowerWatts, watts),
                peakRegenWatts = min(next.peakRegenWatts, watts)
            )
        }
        return next
    }

    override fun ingestNotification(
        chunk: ByteArray,
        current: ExternalControllerTelemetry,
        config: ExternalControllerConfig,
        nowMs: Long,
        uptimeSec: Double
    ): ControllerDecodeResult {
        val fed = accumulator.feed(chunk)
        var telemetry = current
        var validFrames = 0
        var dropped = fed.droppedBytes
        var updated = false
        var diagnostic: String? = null
        for (frame in fed.frames) {
            val family = frame[1].toInt() and 0xFF
            val kind = frame[2].toInt() and 0xFF
            val length = frame[6].toInt() and 0xFF
            val payload = frame.copyOfRange(7, 7 + length)
            if (family == 0x70 && kind == 0x02 &&
                payload.contentEquals(byteArrayOf(0xA5.toByte(), 0x19, 0))
            ) {
                validFrames += 1
                if (!handshakeAckLogged) {
                    handshakeAckLogged = true
                    diagnostic = "蓝石控制器握手已确认，等待实时遥测"
                }
                continue
            }
            // E0 02 is also used for model/identifier replies of different lengths.
            if (family != 0xE0 || kind != 0x02 || length != BSTBLEConstants.REALTIME_PAYLOAD_BYTES) continue
            if (!BSTChecksum.isValidRealtimePayload(payload)) {
                dropped += frame.size
                continue
            }
            val rpm = floatLE(payload, 4)
            val volts = floatLE(payload, 8)
            val amps = floatLE(payload, 12)
            val phaseAmps = floatLE(payload, 16)
            val mos = floatLE(payload, 24)
            val speed = floatLE(payload, 44)
            // Reject whole invalid samples instead of stamping old fields as a fresh reading.
            if (!listOf(rpm, volts, amps, phaseAmps, mos, speed).all { it.isFinite() } ||
                rpm !in 0.0..25_000.0 || speed !in 0.0..350.0 || volts !in 10.0..320.0 ||
                abs(amps) > 1500.0 || abs(phaseAmps) > 3200.0 || mos !in -50.0..220.0
            ) {
                dropped += frame.size
                continue
            }
            validFrames += 1
            receivedRealtime = true
            lastControllerSpeedKmh = speed
            val watts = volts * amps
            telemetry = telemetry.copy(
                rawRpm = rpm.roundToInt(),
                motorRpm = rpm,
                speedKmh = speed * calibration(config),
                packVoltageVolts = volts,
                lineCurrentAmps = amps,
                phaseACurrentAmps = abs(phaseAmps),
                phaseCCurrentAmps = null,
                powerWatts = watts,
                peakPowerWatts = max(telemetry.peakPowerWatts, watts),
                peakRegenWatts = min(telemetry.peakRegenWatts, watts),
                controllerTempC = mos.roundToInt(),
                motorTempC = null,
                batteryPercent = null,
                gear = null,
                brakeActive = null,
                faultFlags = null,
                lastSpeedUpdatedMs = nowMs,
                lastSpeedUpdatedUptimeSec = uptimeSec,
                lastUpdatedMs = nowMs,
                detectedProtocolLabel = BSTBLEConstants.PROTOCOL_LABEL
            )
            updated = true
            if (!protocolLogged) {
                protocolLogged = true
                diagnostic = "蓝石控制器实时协议已确认，使用控制器直接上报车速"
            }
        }
        return ControllerDecodeResult(
            telemetry = telemetry,
            validFrames = validFrames,
            droppedBytes = dropped,
            speedUpdated = updated,
            telemetryUpdated = updated,
            protocolLabel = if (updated) BSTBLEConstants.PROTOCOL_LABEL else null,
            diagnosticMessage = diagnostic
        )
    }

    private fun floatLE(payload: ByteArray, offset: Int): Double {
        val value = Float.fromBits(BSTChecksum.u32LE(payload, offset).toInt())
        // Standstill samples contain tiny denormals with raw bits 30 / 2; they are not state words.
        return if (abs(value) < java.lang.Float.MIN_NORMAL) 0.0 else value.toDouble()
    }

    private fun calibration(config: ExternalControllerConfig): Double =
        if (config.speedCalibrationFactor.isFinite()) config.speedCalibrationFactor.coerceIn(0.70, 1.30) else 1.0
}
