// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core.bms

import com.zyfzsi.ninebotdash.core.ble.BLEDiscoveredDevice
import kotlin.math.max
import kotlin.math.min

/**
 * Strictly read-only BLE driver for the `LSD` framed metering-module family.
 *
 * 1:1 Kotlin port of Swift `LSDMeterBMSDriver.swift`.
 *
 * Field evidence: static analysis of the vendor companion app (`e管家`, uni-app bundle
 * `assets/apps/__UNI__68E9081/www/app-service.js`) shipped for ZEEHO / 极核 AE5 scooters.
 * Only the wire contract (frame layout, opcodes, field offsets) is reimplemented; no vendor code,
 * strings or assets are copied.
 *
 * Protocol notes:
 * - BLE UART bridge (real unit `LDEMO*`): Service `FF00`, Notify `FF01`, Write `FF02`.
 *   `FFE0` / `FFF0` are listed after it as generic UART-bridge fallbacks. The vendor app negotiates
 *   MTU 512 because the realtime reply is a single ~114B notification.
 * - Request frame: `4C 53 44 | src | dst | rw | opcode(2 BE) | len(2 BE) | payload(len) | checksum(2 BE) | 0D 0A`
 *   - `4C 53 44` is ASCII `LSD`; the trailer is CRLF.
 *   - `checksum` is the low 16 bits of the unsigned byte sum of `frame[0 until 10 + len]`, big-endian.
 *   - Request length is `10 + len + 4` (`len + 14`).
 * - Reply framing differs: real captures carry two extra bytes between checksum and `0D 0A`
 *   (`len + 16`, matching the vendor parser constant `Vu = 16`). The driver scans a small window for
 *   the `0D 0A` trailer, prefers a candidate whose checksum verifies, and otherwise accepts a
 *   structurally sane non-`len + 14` layout so measurements are not dropped; see `ingestNotification`.
 * - Addresses: `src = APP (0x0A)`, `dst = BMS (0x0D)` on requests; replies are mirrored
 *   (`src = 0x0D`, `dst = 0x0A`). `rw = 0x00` is READ, `0x10` is WRITE.
 * - Strictly read-only: the outbound whitelist holds only the five `rw = 0x00` info queries below.
 *
 * Verified request frames (byte-exact against the vendor constant table):
 * - BASIC   `4C 53 44 0A 0D 00 00 00 00 00 00 FA 0D 0A`  (opcode `0x0000`)
 * - CELL    `4C 53 44 0A 0D 00 00 01 00 00 00 FB 0D 0A`  (opcode `0x0001`)
 * - VERSION `4C 53 44 0A 0D 00 00 03 00 00 00 FD 0D 0A`  (opcode `0x0003`)
 * - STRING  `4C 53 44 0A 0D 00 00 0C 00 00 01 06 0D 0A`  (opcode `0x000C`, no payload)
 * - CAPACITY `4C 53 44 0A 0D 00 00 0E 00 00 01 08 0D 0A`  (opcode `0x000E`, no payload)
 */
class LSDMeterBMSDriver : BMSDriver {

    companion object {
        val BLE_PROFILE = BMSBLEProfile(
            preferredServiceUUIDs = listOf("FF00", "FFE0", "FFF0"),
            fallbackServiceUUIDs = emptyList(),
            preferredNotifyUUIDs = listOf("FF01", "FFE1", "FFF1"),
            preferredWriteUUIDs = listOf("FF02", "FFE2", "FFF2", "FFE1"),
            nameHintPrefixes = listOf("LDEMO", "LM2", "BPT"),
            manufacturerIds = emptyList(),
            // Vendor app negotiates MTU 512: the realtime reply arrives as one ~114B notification.
            skipMtuRequest = false,
            allowAnyNotifyCharacteristicFallback = true
        )

        const val SRC_APP = 0x0A
        const val SRC_BMS = 0x0D
        const val RW_READ = 0x00
        const val HEADER_LENGTH = 10
        const val CHECKSUM_LENGTH = 2
        /** Longest payload accepted while resyncing; anything above is treated as a false magic match. */
        const val MAX_PAYLOAD_LENGTH = 512
        /** Replies may carry extra bytes between checksum and trailer (vendor `Vu = 16`). */
        const val REPLY_PADDING_LENGTH = 2
        /** How far past `len + 14` the real trailer may sit in a reply. */
        const val REPLY_SCAN_EXTRA = 8
        /** How many malformed frames are dumped as hex into the diagnostics log. */
        const val MAX_UNPARSED_SAMPLES = 6

        const val OP_BASIC = 0x0000
        const val OP_CELL = 0x0001
        const val OP_VERSION = 0x0003
        const val OP_BATTERY_STRING_NUM = 0x000C
        /** Pack capacity / remaining capacity, both as `u16 * 10` milli-amp-hours. */
        const val OP_CAPACITY_INFO = 0x000E

        const val REQUEST_TIMEOUT_SEC = 1.5
        const val MIN_REQUEST_INTERVAL_SEC = 0.25
        const val CELL_POLL_INTERVAL_SEC = 8.0

        /** Bit 24 in BASIC `protectBits` indicates normal charging-in-progress, not a protection fault. */
        const val PROTECT_BIT_CHARGING = 1 shl 24

        /** Raw temperature offsets are 0.1 K with a 273.1 K bias (`(raw - 2731) / 10` °C). */
        const val TEMPERATURE_BIAS_TENTHS_KELVIN = 2731

        /**
         * Vendor device category marks that map to this driver: `LM2209` / `LM2375` energy meter,
         * `LM2417` 3rd-gen, and the `LDEMO` series (e.g. `LDEMO200ACxxxx`, the 极核 AE5 meter).
         */
        val DEVICE_CATEGORY_MARKS = listOf("LDEMO", "LM2209", "LM2375", "LM2417", "LM2205")

        private val TRAILER = byteArrayOf(0x0D, 0x0A)

        /** Builds a read-only `LSD` query frame; the checksum covers header + payload only. */
        fun makeReadFrame(opcode: Int, payload: ByteArray = ByteArray(0)): ByteArray {
            val frame = ArrayList<Byte>(HEADER_LENGTH + payload.size + 4)
            frame.add(0x4C.toByte()); frame.add(0x53.toByte()); frame.add(0x44.toByte())
            frame.add(SRC_APP.toByte()); frame.add(SRC_BMS.toByte()); frame.add(RW_READ.toByte())
            frame.add(((opcode shr 8) and 0xFF).toByte()); frame.add((opcode and 0xFF).toByte())
            frame.add(((payload.size shr 8) and 0xFF).toByte()); frame.add((payload.size and 0xFF).toByte())
            for (b in payload) frame.add(b)
            var sum = 0
            for (b in frame) sum = (sum + (b.toInt() and 0xFF)) and 0xFFFF
            frame.add(((sum shr 8) and 0xFF).toByte())
            frame.add((sum and 0xFF).toByte())
            frame.addAll(TRAILER.toList())
            return frame.toByteArray()
        }

        val basicCommand: ByteArray = makeReadFrame(OP_BASIC)
        val cellCommand: ByteArray = makeReadFrame(OP_CELL)
        val versionCommand: ByteArray = makeReadFrame(OP_VERSION)
        val batteryStringNumCommand: ByteArray = makeReadFrame(OP_BATTERY_STRING_NUM)
        val capacityInfoCommand: ByteArray = makeReadFrame(OP_CAPACITY_INFO)

        val allReadCommands: List<ByteArray> = listOf(
            basicCommand, cellCommand, versionCommand, batteryStringNumCommand, capacityInfoCommand
        )

        /** Boundary read-only whitelist: byte-for-byte equality against the five known query frames. */
        fun isPermittedReadOnlyCommand(data: ByteArray): Boolean =
            allReadCommands.any { it.contentEquals(data) }

        /**
         * Meter BLE names carry the vendor category mark (e.g. `LM2209-1234`); a bare `FFE0`
         * advertisement is deliberately not enough to claim the device.
         */
        fun looksLikeLSDMeterDeviceName(rawName: String): Boolean {
            val upper = rawName.trim().uppercase()
            if (upper.isEmpty()) return false
            if (upper.startsWith("BPT")) return true
            if (upper.startsWith("LM") && upper.length >= 6) {
                val digits = upper.substring(2, 6)
                if (digits.all { it.isDigit() }) return true
            }
            return DEVICE_CATEGORY_MARKS.any { upper.contains(it) }
        }

        /** `(raw - 2731) / 10` °C; `0x0000` and `0xFFFF` mean "no probe". */
        fun temperatureCelsius(raw: Int): Double? {
            if (raw == 0 || raw == 0xFFFF) return null
            val celsius = (raw - TEMPERATURE_BIAS_TENTHS_KELVIN) / 10.0
            return if (celsius in -40.0..125.0) celsius else null
        }
    }

    override val kind: BMSKind = BMSKind.LSD
    override val bleProfile: BMSBLEProfile = BLE_PROFILE

    private val frameBuffer = ArrayList<Byte>(256)
    private var pendingOpcode: Int? = null
    private var pendingSentUptimeSec: Double? = null
    private var lastBasicUptimeSec: Double? = null
    private var lastCellUptimeSec: Double? = null
    private var didSendVersion = false
    private var didSendStringNum = false
    private var didSendCapacityInfo = false
    private var declaredStringCount: Int? = null
    private var hasReceivedValidDataFrame = false
    private var unparsedSamples = 0
    private var fallbackAcceptedSamples = 0
    private var diagnosticNote: String? = null

    override fun reset() {
        frameBuffer.clear()
        pendingOpcode = null
        pendingSentUptimeSec = null
        lastBasicUptimeSec = null
        lastCellUptimeSec = null
        didSendVersion = false
        didSendStringNum = false
        didSendCapacityInfo = false
        declaredStringCount = null
        hasReceivedValidDataFrame = false
        unparsedSamples = 0
        fallbackAcceptedSamples = 0
        diagnosticNote = null
    }

    override fun matchConfidence(device: BLEDiscoveredDevice): Int {
        val rawName = device.name.trim()
        if (!looksLikeLSDMeterDeviceName(rawName)) return 0
        var score = 90
        if (device.advertisedServiceUUIDs.any {
                BMSChecksum.uuidMatches(it, "FF00") || BMSChecksum.uuidMatches(it, "FFE0")
            }
        ) {
            score += 5
        }
        return score
    }

    override fun initialHandshakeFrames(): List<ByteArray> {
        frameBuffer.clear()
        pendingOpcode = OP_BASIC
        pendingSentUptimeSec = null
        lastBasicUptimeSec = null
        lastCellUptimeSec = null
        didSendVersion = false
        didSendStringNum = false
        didSendCapacityInfo = false
        hasReceivedValidDataFrame = false
        unparsedSamples = 0
        fallbackAcceptedSamples = 0
        diagnosticNote = null
        return listOf(basicCommand)
    }

    override fun nextPollFrames(
        uptimeSec: Double,
        connectedAtUptimeSec: Double,
        lastValidFrameUptimeSec: Double?,
        lastPollUptimeSec: Double?,
        pollIntervalSec: Double
    ): List<ByteArray> {
        val lastSent = pendingSentUptimeSec ?: lastPollUptimeSec ?: connectedAtUptimeSec

        if (pendingOpcode != null) {
            if ((uptimeSec - lastSent) < REQUEST_TIMEOUT_SEC) return emptyList()
            // Timed-out exchange: drop the partial tail before the next request.
            frameBuffer.clear()
            if (!hasReceivedValidDataFrame && lastValidFrameUptimeSec == null) {
                pendingOpcode = OP_BASIC
                pendingSentUptimeSec = uptimeSec
                return listOf(basicCommand)
            }
            pendingOpcode = null
        }

        if ((uptimeSec - lastSent) < MIN_REQUEST_INTERVAL_SEC) return emptyList()

        val basicInterval = min(max(pollIntervalSec, 0.3), 1.0)

        // Metadata first: one-shot version / string-count / capacity probes, then steady rotation.
        // Mark one-shot probes & cell cadence on dispatch so an unsupported opcode timing out never
        // starves realtime BASIC polling.
        if (!didSendVersion && (uptimeSec - connectedAtUptimeSec) >= 0.5) {
            didSendVersion = true
            pendingOpcode = OP_VERSION
            pendingSentUptimeSec = uptimeSec
            return listOf(versionCommand)
        }
        if (!didSendStringNum && (uptimeSec - connectedAtUptimeSec) >= 1.2) {
            didSendStringNum = true
            pendingOpcode = OP_BATTERY_STRING_NUM
            pendingSentUptimeSec = uptimeSec
            return listOf(batteryStringNumCommand)
        }
        if (!didSendCapacityInfo && (uptimeSec - connectedAtUptimeSec) >= 1.6) {
            didSendCapacityInfo = true
            pendingOpcode = OP_CAPACITY_INFO
            pendingSentUptimeSec = uptimeSec
            return listOf(capacityInfoCommand)
        }
        if ((uptimeSec - (lastCellUptimeSec ?: connectedAtUptimeSec)) >= CELL_POLL_INTERVAL_SEC) {
            lastCellUptimeSec = uptimeSec
            pendingOpcode = OP_CELL
            pendingSentUptimeSec = uptimeSec
            return listOf(cellCommand)
        }
        if ((uptimeSec - (lastBasicUptimeSec ?: connectedAtUptimeSec)) >= basicInterval) {
            pendingOpcode = OP_BASIC
            pendingSentUptimeSec = uptimeSec
            return listOf(basicCommand)
        }
        return emptyList()
    }

    override fun ingestNotification(
        chunk: ByteArray,
        telemetry: BMSTelemetry,
        nowWallMs: Long,
        uptimeSec: Double
    ): Pair<BMSTelemetry, BMSDecodeResult> {
        if (chunk.isEmpty()) return telemetry to BMSDecodeResult()
        for (b in chunk) frameBuffer.add(b)

        var tel = telemetry
        var validFrames = 0
        var droppedBytes = 0
        var telemetryUpdated = false
        var detectedKind: BMSKind? = null
        var protocolLabel: String? = null

        while (true) {
            val magicStart = indexOfMagic(0)
            if (magicStart == null) {
                // Keep a possible partial magic prefix, drop everything else.
                val keep = min(2, frameBuffer.size)
                val drop = frameBuffer.size - keep
                if (drop > 0) {
                    dropHead(drop)
                    droppedBytes += drop
                }
                break
            }
            if (magicStart > 0) {
                dropHead(magicStart)
                droppedBytes += magicStart
            }
            if (frameBuffer.size < HEADER_LENGTH) break

            val payloadLength = ((frameBuffer[8].toInt() and 0xFF) shl 8) or (frameBuffer[9].toInt() and 0xFF)
            if (payloadLength > MAX_PAYLOAD_LENGTH) {
                dropHead(1)
                droppedBytes += 1
                continue
            }
            // Requests are `len + 14` bytes, but replies are framed differently: real captures from
            // LDEMO-series meters show a `0D 0A` trailer whose distance from the length field
            // does not match our request layout, and the checksum sits either at `len + 10` or
            // `len + 12`. So: accept any trailer position in a small window, prefer the one whose
            // checksum verifies, and (documented fallback) take a structurally sane frame whose
            // checksum rule is still unknown rather than dropping a valid measurement.
            val baseLength = HEADER_LENGTH + payloadLength + CHECKSUM_LENGTH + TRAILER.size

            // Any trailer in the scan window may be the real end; prefer the frame whose checksum
            // verifies, then any layout that is NOT our request layout (`len + 14`). A frame with
            // our own layout but a bad checksum stays rejected - that is a corrupt packet.
            val trailerCandidates = ArrayList<Int>(4)
            for (candidate in baseLength..(baseLength + REPLY_SCAN_EXTRA)) {
                if (frameBuffer.size < candidate) break
                if ((frameBuffer[candidate - 2].toInt() and 0xFF) == 0x0D &&
                    (frameBuffer[candidate - 1].toInt() and 0xFF) == 0x0A
                ) trailerCandidates.add(candidate)
            }

            var chosenLength = -1
            var checksumVerified = false
            val headerPlusPayload = HEADER_LENGTH + payloadLength
            var baseSum = 0
            if (frameBuffer.size >= headerPlusPayload) {
                for (i in 0 until headerPlusPayload) baseSum = (baseSum + (frameBuffer[i].toInt() and 0xFF)) and 0xFFFF
            }
            for (candidate in trailerCandidates) {
                val trailerStart = candidate - TRAILER.size
                // 1) Standard checksum at `len + 10` covering `0 until len + 10`.
                if (headerPlusPayload + CHECKSUM_LENGTH <= trailerStart) {
                    val wireAtPayloadEnd = ((frameBuffer[headerPlusPayload].toInt() and 0xFF) shl 8) or
                        (frameBuffer[headerPlusPayload + 1].toInt() and 0xFF)
                    if (baseSum == wireAtPayloadEnd) {
                        chosenLength = candidate
                        checksumVerified = true
                        break
                    }
                }
                // 2) Vendor `Vu = 16` layout: checksum at `candidate - 4` (`trailerStart - 2`),
                //    matching either `sum(0 until len + 10)` or `sum(0 until trailerStart - 2)`.
                val tailChecksumOffset = trailerStart - CHECKSUM_LENGTH
                if (tailChecksumOffset > headerPlusPayload && tailChecksumOffset + CHECKSUM_LENGTH <= trailerStart) {
                    val wireAtTail = ((frameBuffer[tailChecksumOffset].toInt() and 0xFF) shl 8) or
                        (frameBuffer[tailChecksumOffset + 1].toInt() and 0xFF)
                    if (baseSum == wireAtTail) {
                        chosenLength = candidate
                        checksumVerified = true
                        break
                    }
                    var extendedSum = baseSum
                    for (i in headerPlusPayload until tailChecksumOffset) {
                        extendedSum = (extendedSum + (frameBuffer[i].toInt() and 0xFF)) and 0xFFFF
                    }
                    if (extendedSum == wireAtTail) {
                        chosenLength = candidate
                        checksumVerified = true
                        break
                    }
                }
            }
            if (chosenLength < 0 &&
                (frameBuffer[3].toInt() and 0xFF) == SRC_BMS &&
                (frameBuffer[4].toInt() and 0xFF) == SRC_APP &&
                (frameBuffer[5].toInt() and 0xFF) == RW_READ
            ) {
                chosenLength = trailerCandidates.firstOrNull { it != baseLength } ?: -1
            }

            if (chosenLength < 0) {
                // Wait only until the shortest padded layout could be complete; past that the
                // bytes at our own layout's trailer position are simply not a frame end.
                if (frameBuffer.size < baseLength + REPLY_PADDING_LENGTH) break
                if (unparsedSamples < MAX_UNPARSED_SAMPLES) {
                    unparsedSamples += 1
                    diagnosticNote = describeUnparsedFrame(payloadLength, baseLength)
                }
                dropHead(1)
                droppedBytes += 1
                continue
            }

            val totalLength = chosenLength
            val frame = IntArray(totalLength) { frameBuffer[it].toInt() and 0xFF }
            dropHead(totalLength)

            if (!checksumVerified) {
                if (fallbackAcceptedSamples < MAX_UNPARSED_SAMPLES) {
                    fallbackAcceptedSamples += 1
                    diagnosticNote = "[LSD] 校验规则未定，已按尾部 $chosenLength 接受 $payloadLength 字节负载（尾标前 8B: " +
                        (maxOf(0, chosenLength - 10) until chosenLength - 2)
                            .joinToString(" ") { String.format("%02X", frame[it]) } + "）"
                }
            }

            val src = frame[3]
            val dst = frame[4]
            val rw = frame[5]
            val opcode = (frame[6] shl 8) or frame[7]
            // Structurally valid but not an App-directed read reply (e.g. the app's own echo).
            if (src != SRC_BMS || dst != SRC_APP || rw != RW_READ) continue

            val payload = frame.copyOfRange(HEADER_LENGTH, HEADER_LENGTH + payloadLength)
            when (opcode) {
                OP_BASIC -> {
                    val next = decodeBasic(payload, tel, nowWallMs, uptimeSec)
                    if (next != null) {
                        tel = next
                        hasReceivedValidDataFrame = true
                        lastBasicUptimeSec = uptimeSec
                        validFrames += 1
                        telemetryUpdated = true
                        detectedKind = BMSKind.LSD
                        protocolLabel = tel.detectedProtocolLabel
                        if (pendingOpcode == OP_BASIC) pendingOpcode = null
                    }
                }

                OP_CELL -> {
                    val next = decodeCells(payload, tel)
                    if (next != null) {
                        tel = next
                        lastCellUptimeSec = uptimeSec
                        if (hasReceivedValidDataFrame) {
                            telemetryUpdated = true
                            detectedKind = BMSKind.LSD
                            protocolLabel = tel.detectedProtocolLabel
                        }
                        if (pendingOpcode == OP_CELL) pendingOpcode = null
                    }
                }

                OP_VERSION -> {
                    didSendVersion = true
                    val text = decodeString(payload)
                    if (!text.isNullOrEmpty()) {
                        tel = tel.copy(firmwareVersion = text)
                        if (hasReceivedValidDataFrame) telemetryUpdated = true
                    }
                    if (pendingOpcode == OP_VERSION) pendingOpcode = null
                }

                OP_BATTERY_STRING_NUM -> {
                    didSendStringNum = true
                    val count = payload.getOrNull(0) ?: 0
                    if (count in 1..64) {
                        declaredStringCount = count
                        if (tel.cellVoltagesVolts.isEmpty()) tel = tel.copy(cellCount = count)
                        if (hasReceivedValidDataFrame) telemetryUpdated = true
                    }
                    if (pendingOpcode == OP_BATTERY_STRING_NUM) pendingOpcode = null
                }

                OP_CAPACITY_INFO -> {
                    didSendCapacityInfo = true
                    val capacities = decodeCapacityInfo(payload)
                    if (capacities != null) {
                        tel = tel.copy(
                            designCapacityAh = capacities.first,
                            remainingCapacityAh = capacities.second
                                ?: tel.remainingCapacityAh
                        )
                        if (hasReceivedValidDataFrame) telemetryUpdated = true
                    }
                    if (pendingOpcode == OP_CAPACITY_INFO) pendingOpcode = null
                }
            }
        }

        if (frameBuffer.size > 1024) {
            val drop = frameBuffer.size - 256
            dropHead(drop)
            droppedBytes += drop
        }

        val note = diagnosticNote
        diagnosticNote = null
        return tel to BMSDecodeResult(
            validFrames = validFrames,
            droppedBytes = droppedBytes,
            telemetryUpdated = telemetryUpdated,
            detectedKind = detectedKind,
            protocolLabel = protocolLabel,
            diagnosticMessage = note
        )
    }

    // MARK: - BASIC (0x0000) realtime payload

    /**
     * Field map recovered from the vendor app's BASIC branch. Offsets are absolute payload offsets,
     * all multi-byte integers big-endian.
     */
    private fun decodeBasic(
        payload: IntArray,
        tel: BMSTelemetry,
        nowWallMs: Long,
        uptimeSec: Double
    ): BMSTelemetry? {
        if (payload.size < 31) return null
        val rawVoltage = readU16(payload, 0) ?: return null
        val rawCurrent = readI32(payload, 2) ?: return null

        val voltage = rawVoltage / 100.0
        if (voltage < 0.0 || voltage > 200.0) return null
        val current = rawCurrent / 1000.0

        val mosByte = (readU16(payload, 12) ?: 0) and 0xFF
        val ambient = temperatureCelsius(readU16(payload, 14) ?: -1)
        val cellTemp = temperatureCelsius(readU16(payload, 16) ?: -1)
        val mosTemp = temperatureCelsius(readU16(payload, 18) ?: -1)
        val pcbTemp = temperatureCelsius(readU16(payload, 20) ?: -1)

        val temperatures = ArrayList<Double>(8)
        cellTemp?.let { temperatures.add(it) }
        ambient?.let { temperatures.add(it) }
        pcbTemp?.let { temperatures.add(it) }
        // 16 NTC slots from offset 64; the high 2 bits encode open/short/abnormal NTC status.
        for (index in 0 until 16) {
            val raw = readU16(payload, 64 + index * 2) ?: break
            if (raw == 0 || raw == 0xFFFF) continue
            temperatureCelsius(raw and 0x3FFF)?.let { temperatures.add(it) }
        }

        val protectBits = readU32(payload, 42) ?: 0
        val alarmProtectBits = protectBits and PROTECT_BIT_CHARGING.inv()
        val errorBits = readU32(payload, 46) ?: 0
        val balanceBits = readU32(payload, 51) ?: 0

        var next = tel.copy(
            packVoltageVolts = voltage,
            currentAmps = current,
            socPercent = payload.getOrNull(30)?.let { it.coerceIn(0, 100) },
            cellCount = tel.cellCount ?: declaredStringCount,
            chargeMosfetOn = (mosByte and 0x01) == 0x01,
            dischargeMosfetOn = (mosByte and 0x02) == 0x02,
            mosfetTempC = mosTemp,
            temperaturesC = if (temperatures.isEmpty()) tel.temperaturesC else temperatures,
            cycleCount = readU16(payload, 39),
            // Capacity is *not* taken from BASIC: the vendor app reads both pack and remaining
            // capacity from the `0x000E` config read-back (`u16 * 10` mAh). Deriving them here
            // would overwrite that once-per-session good value every 300 ms.
            remainingCapacityAh = tel.remainingCapacityAh,
            designCapacityAh = tel.designCapacityAh,
            balancingActive = balanceBits != 0,
            faultCode = errorBits.toLong() and 0xFFFFFFFFL,
            faultSummary = when {
                errorBits != 0 -> String.format("故障码 0x%08X", errorBits)
                alarmProtectBits != 0 -> String.format("保护 0x%08X", alarmProtectBits)
                else -> null
            },
            detectedKind = BMSKind.LSD,
            detectedProtocolLabel = "里德计量器 (e管家 / 极核)",
            lastUpdatedMs = nowWallMs,
            lastUpdatedUptimeSec = uptimeSec
        )
        next = next.withRefreshedDerivedMetrics()
        return next
    }

    /** CELL (0x0001): packed big-endian millivolts, two bytes per cell. */
    private fun decodeCells(payload: IntArray, tel: BMSTelemetry): BMSTelemetry? {
        if (payload.size < 2) return null
        val voltages = ArrayList<Double>(payload.size / 2)
        var index = 0
        while (index + 1 < payload.size) {
            val millivolts = (payload[index] shl 8) or payload[index + 1]
            index += 2
            // 0x0000 marks a non-populated slot on some firmwares.
            if (millivolts == 0) continue
            if (millivolts < 500 || millivolts > 5000) continue
            voltages.add(millivolts / 1000.0)
        }
        if (voltages.isEmpty()) return null
        return tel.copy(
            cellCount = voltages.size,
            cellVoltagesVolts = voltages
        ).withRefreshedDerivedMetrics()
    }

    /**
     * `0x000E` capacity config read-back: `u16 * 10` milli-amp-hours at offset 0 (pack capacity)
     * and offset 2 (remaining capacity). The vendor app renders both as `mAh / 1000` Ah, e.g.
     * `2300` -> 23 Ah and `1774` -> 17.74 Ah, so the tens-of-mAh scale is byte-accurate.
     */
    private fun decodeCapacityInfo(payload: IntArray): Pair<Double, Double?>? {
        if (payload.size < 4) return null
        fun scaled(mAhTens: Int): Double? {
            if (mAhTens <= 0) return null
            val ampHours = mAhTens * 10 / 1000.0
            return if (ampHours in 0.1..1000.0) ampHours else null
        }
        val pack = scaled((payload[0] shl 8) or payload[1]) ?: return null
        val remaining = scaled((payload[2] shl 8) or payload[3])
        return pack to remaining
    }

    private fun decodeString(payload: IntArray): String? {
        if (payload.isEmpty()) return null
        val zero = payload.indexOf(0)
        val bytes = if (zero >= 0) payload.copyOfRange(0, zero) else payload
        if (bytes.isEmpty()) return null
        val text = String(ByteArray(bytes.size) { bytes[it].toByte() }, Charsets.UTF_8)
            .trim()
        if (text.isEmpty()) return null
        if (!text.all { it.code in 32..126 }) return null
        return text
    }

    // MARK: - Buffer helpers

    /** Full-frame dump used when a reply cannot be delimited/verified, so the wire truth is logged. */
    private fun describeUnparsedFrame(payloadLength: Int, baseLength: Int): String {
        val limit = min(frameBuffer.size, 160)
        val hex = (0 until limit).joinToString(" ") {
            String.format("%02X", frameBuffer[it].toInt() and 0xFF)
        }
        val trailers = (baseLength..(baseLength + REPLY_SCAN_EXTRA)).filter {
            it <= frameBuffer.size &&
                (frameBuffer[it - 2].toInt() and 0xFF) == 0x0D &&
                (frameBuffer[it - 1].toInt() and 0xFF) == 0x0A
        }
        val probes = intArrayOf(HEADER_LENGTH + payloadLength, HEADER_LENGTH + payloadLength + 2)
            .filter { it + 1 < frameBuffer.size }
            .joinToString(" | ") { offset ->
                var sum = 0
                for (i in 0 until offset) sum = (sum + (frameBuffer[i].toInt() and 0xFF)) and 0xFFFF
                val wire = ((frameBuffer[offset].toInt() and 0xFF) shl 8) or
                    (frameBuffer[offset + 1].toInt() and 0xFF)
                String.format("sum@%d=0x%04X wire=0x%04X", offset, sum, wire)
            }
        return "[LSD] 无法定界 len=$payloadLength buf=${frameBuffer.size} 尾标候选=$trailers | $probes | 前${limit}B: $hex"
    }

    private fun indexOfMagic(from: Int): Int? {
        if (frameBuffer.size < 3) return null
        var index = from
        while (index + 2 < frameBuffer.size) {
            if (frameBuffer[index].toInt() and 0xFF == 0x4C &&
                frameBuffer[index + 1].toInt() and 0xFF == 0x53 &&
                frameBuffer[index + 2].toInt() and 0xFF == 0x44
            ) {
                return index
            }
            index += 1
        }
        return null
    }

    private fun dropHead(count: Int) {
        if (count <= 0) return
        repeat(min(count, frameBuffer.size)) { frameBuffer.removeAt(0) }
    }

    private fun readU16(bytes: IntArray, offset: Int): Int? {
        if (offset < 0 || offset + 2 > bytes.size) return null
        return (bytes[offset] shl 8) or bytes[offset + 1]
    }

    private fun readU32(bytes: IntArray, offset: Int): Int? {
        if (offset < 0 || offset + 4 > bytes.size) return null
        return ((bytes[offset] shl 24) or (bytes[offset + 1] shl 16) or
            (bytes[offset + 2] shl 8) or bytes[offset + 3])
    }

    private fun readI32(bytes: IntArray, offset: Int): Int? = readU32(bytes, offset)
}
