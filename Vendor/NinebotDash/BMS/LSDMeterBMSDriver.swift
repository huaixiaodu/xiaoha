// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Strictly read-only BLE driver for the `LSD` framed metering-module family.
///
/// Field evidence: static analysis of the vendor companion app (`e管家` / `eguanjia`, uni-app bundle
/// `assets/apps/__UNI__68E9081/www/app-service.js`) that ships with ZEEHO / 极核 AE5 scooters.
/// Only the wire contract (frame layout, opcodes, field offsets) is reimplemented here; no vendor code,
/// strings or assets are copied.
///
/// Protocol notes:
/// - BLE UART bridge (real unit `LDEMO*`): Service `FF00`, Notify `FF01`, Write `FF02`.
///   `FFE0` / `FFF0` are listed after it as generic UART-bridge fallbacks. The vendor app requests a
///   512-byte MTU, required because the realtime reply is ~114 bytes and arrives as one notification.
/// - Request frame: `4C 53 44 | src(1) | dst(1) | rw(1) | opcode(2 BE) | len(2 BE) | payload(len) | checksum(2 BE) | 0D 0A`
///   - `4C 53 44` is ASCII `LSD`; the trailer is CRLF.
///   - `checksum` is the low 16 bits of the unsigned byte sum of `frame[0 ..< 10 + len]`, big-endian.
///   - Request length is `10 + len + 4` (`len + 14`).
/// - Reply framing differs: real captures carry two extra bytes between checksum and `0D 0A`
///   (`len + 16`, matching the vendor parser constant `Vu = 16`). The driver scans a small window for
///   the `0D 0A` trailer, prefers a candidate whose checksum verifies, and otherwise accepts a
///   structurally sane non-`len + 14` layout so measurements are not dropped; see `ingestNotification`.
/// - Addresses: `src = APP (0x0A)`, `dst = BMS (0x0D)` on requests; replies are mirrored
///   (`src = 0x0D`, `dst = 0x0A`). `rw = 0x00` is READ, `0x10` is WRITE.
/// - Strictly read-only: the outbound whitelist contains only the five `rw = 0x00` info-query frames below.
///   No parameter write, MOSFET switch, calibration, sleep or reboot opcode is ever emitted.
///
/// Verified request frames (byte-exact, checksum recomputed and cross-checked against the vendor app):
/// - BASIC    `4C 53 44 0A 0D 00 00 00 00 00 00 FA 0D 0A`  (opcode `0x0000`)
/// - CELL     `4C 53 44 0A 0D 00 00 01 00 00 00 FB 0D 0A`  (opcode `0x0001`)
/// - VERSION  `4C 53 44 0A 0D 00 00 03 00 00 00 FD 0D 0A`  (opcode `0x0003`)
/// - STRING   `4C 53 44 0A 0D 00 00 0C 00 00 01 06 0D 0A`  (opcode `0x000C`, no payload)
/// - CAPACITY `4C 53 44 0A 0D 00 00 0E 00 00 01 08 0D 0A`  (opcode `0x000E`, no payload)
public final class LSDMeterBMSDriver: BMSDriver {
    public static let bleProfileStatic = BMSBLEProfile(
        preferredServiceUUIDs: ["FF00", "FFE0", "FFF0"],
        fallbackServiceUUIDs: [],
        preferredNotifyUUIDs: ["FF01", "FFE1", "FFF1"],
        preferredWriteUUIDs: ["FF02", "FFE2", "FFF2", "FFE1"],
        nameHintPrefixes: ["LDEMO", "LM2", "BPT"],
        manufacturerIDs: [],
        // The vendor app requests MTU 512: the realtime reply is one ~114B notification.
        skipMtuRequest: false,
        allowAnyNotifyCharacteristicFallback: true
    )

    // MARK: - Wire constants

    public static let srcApp: UInt8 = 0x0A
    public static let srcBms: UInt8 = 0x0D
    public static let rwRead: UInt8 = 0x00
    public static let headerLength = 10
    public static let checksumLength = 2
    public static let trailer: [UInt8] = [0x0D, 0x0A]
    /// Longest payload accepted while resyncing; anything above is treated as a false magic match.
    public static let maxPayloadLength = 512
    /// Replies may carry two extra bytes between checksum and trailer (vendor `Vu = 16`).
    public static let replyPaddingLength = 2
    /// How far past `len + 14` the real trailer may sit in a reply.
    public static let replyScanExtra = 8
    /// How many malformed frames are dumped as hex into the diagnostics log.
    public static let maxUnparsedSamples = 6

    public static let opBasic: UInt16 = 0x0000
    public static let opCell: UInt16 = 0x0001
    public static let opVersion: UInt16 = 0x0003
    public static let opBatteryStringNum: UInt16 = 0x000C
    /// Pack capacity / remaining capacity, both as `u16 * 10` milli-amp-hours.
    public static let opCapacityInfo: UInt16 = 0x000E

    public static let requestTimeoutSec: TimeInterval = 1.5
    public static let minRequestIntervalSec: TimeInterval = 0.25
    public static let cellPollIntervalSec: TimeInterval = 8.0
    public static let metadataPollIntervalSec: TimeInterval = 2.0

    /// Bit 24 in BASIC `protectBits` indicates normal charging-in-progress, not a protection fault.
    public static let protectBitCharging: UInt32 = 1 << 24

    /// Raw temperature offsets are expressed in 0.1 K with a 273.1 K bias (`(raw - 2731) / 10` °C).
    public static let temperatureBiasTenthsKelvin = 2731
    /// Vendor-device category marks that map to this driver (`LM2205` meter display, `LM2209` / `LM2375`
    /// energy meter, `LM2417` 3rd-gen meter, `LM2238` BMS board — the meter models are the LSD peers).
    public static let deviceCategoryMarks = ["LDEMO", "LM2209", "LM2375", "LM2417", "LM2205"]

    // MARK: - Frame building

    /// Builds a read-only `LSD` query frame; the checksum covers header + payload only.
    public static func makeReadFrame(opcode: UInt16, payload: [UInt8] = []) -> Data {
        var frame: [UInt8] = [
            0x4C, 0x53, 0x44,
            srcApp, srcBms, rwRead,
            UInt8((opcode >> 8) & 0xFF), UInt8(opcode & 0xFF),
            UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)
        ]
        frame.append(contentsOf: payload)
        var sum = 0
        for byte in frame { sum = (sum + Int(byte)) & 0xFFFF }
        frame.append(UInt8((sum >> 8) & 0xFF))
        frame.append(UInt8(sum & 0xFF))
        frame.append(contentsOf: trailer)
        return Data(frame)
    }

    public static let basicCommand = makeReadFrame(opcode: opBasic)
    public static let cellCommand = makeReadFrame(opcode: opCell)
    public static let versionCommand = makeReadFrame(opcode: opVersion)
    public static let batteryStringNumCommand = makeReadFrame(opcode: opBatteryStringNum)
    public static let capacityInfoCommand = makeReadFrame(opcode: opCapacityInfo)

    public static let allReadCommands: [Data] = [
        basicCommand, cellCommand, versionCommand, batteryStringNumCommand, capacityInfoCommand
    ]

    /// Boundary read-only whitelist: byte-for-byte equality against the five known query frames.
    public static func isPermittedReadOnlyCommand(_ data: Data) -> Bool {
        allReadCommands.contains(data)
    }

    // MARK: - BMSDriver

    public var kind: BMSKind { .lsd }
    public var bleProfile: BMSBLEProfile { Self.bleProfileStatic }

    private var frameBuffer: [UInt8] = []
    private var pendingOpcode: UInt16?
    private var pendingSentUptime: TimeInterval?
    private var lastBasicUptime: TimeInterval?
    private var lastCellUptime: TimeInterval?
    private var didSendVersion = false
    private var didSendStringNum = false
    private var didSendCapacityInfo = false
    private var declaredStringCount: Int?
    private var hasReceivedValidDataFrame = false
    private var unparsedSamples = 0
    private var fallbackAcceptedSamples = 0

    public init() {}

    public func reset() {
        frameBuffer.removeAll(keepingCapacity: true)
        pendingOpcode = nil
        pendingSentUptime = nil
        lastBasicUptime = nil
        lastCellUptime = nil
        didSendVersion = false
        didSendStringNum = false
        didSendCapacityInfo = false
        declaredStringCount = nil
        hasReceivedValidDataFrame = false
        unparsedSamples = 0
        fallbackAcceptedSamples = 0
    }

    /// Meter BLE names carry the vendor category mark (e.g. `LM2209-1234`); a bare `FFE0` advertisement is
    /// deliberately not enough to claim the device so AutoDetect ordering stays unbiased.
    public static func looksLikeLSDMeterDeviceName(_ rawName: String) -> Bool {
        let upper = rawName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !upper.isEmpty else { return false }
        if upper.hasPrefix("BPT") { return true }
        // `LM` + 4 digits, or one of the known category marks anywhere in the advertised name.
        if upper.hasPrefix("LM"), upper.count >= 6 {
            let digits = upper.dropFirst(2).prefix(4)
            if digits.allSatisfy({ $0.isNumber }) { return true }
        }
        return deviceCategoryMarks.contains { upper.contains($0) }
    }

    public func matchConfidence(for device: BLEDiscoveredDevice) -> Int {
        let rawName = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.looksLikeLSDMeterDeviceName(rawName) else { return 0 }
        var score = 90
        if device.advertisedServiceUUIDs.contains(where: {
            BMSChecksum.uuidMatches($0, expected: "FF00") || BMSChecksum.uuidMatches($0, expected: "FFE0")
        }) {
            score += 5
        }
        return score
    }

    public func initialHandshakeFrames() -> [Data] {
        frameBuffer.removeAll(keepingCapacity: true)
        pendingOpcode = Self.opBasic
        pendingSentUptime = nil
        lastBasicUptime = nil
        lastCellUptime = nil
        didSendVersion = false
        didSendStringNum = false
        didSendCapacityInfo = false
        hasReceivedValidDataFrame = false
        unparsedSamples = 0
        fallbackAcceptedSamples = 0
        return [Self.basicCommand]
    }

    public func nextPollFrames(
        uptime: TimeInterval,
        connectedAtUptime: TimeInterval,
        lastValidFrameUptime: TimeInterval?,
        lastPollUptime: TimeInterval?,
        pollIntervalSec: TimeInterval
    ) -> [Data] {
        let lastSent = pendingSentUptime ?? lastPollUptime ?? connectedAtUptime

        if let pending = pendingOpcode {
            guard (uptime - lastSent) >= Self.requestTimeoutSec else { return [] }
            // Timed-out exchange: drop the partial tail before the next request.
            frameBuffer.removeAll(keepingCapacity: true)
            if !hasReceivedValidDataFrame && lastValidFrameUptime == nil {
                pendingOpcode = Self.opBasic
                pendingSentUptime = uptime
                return [Self.basicCommand]
            }
            _ = pending
            pendingOpcode = nil
        }

        guard (uptime - lastSent) >= Self.minRequestIntervalSec else { return [] }
        guard let frame = nextDueFrame(uptime: uptime, connectedAtUptime: connectedAtUptime, pollIntervalSec: pollIntervalSec) else {
            return []
        }
        return [frame]
    }

    private func nextDueFrame(
        uptime: TimeInterval,
        connectedAtUptime: TimeInterval,
        pollIntervalSec: TimeInterval
    ) -> Data? {
        func start(_ opcode: UInt16, _ frame: Data) -> Data {
            pendingOpcode = opcode
            pendingSentUptime = uptime
            return frame
        }

        let basicInterval = Swift.min(Swift.max(pollIntervalSec, 0.3), 1.0)

        // Metadata first: one-shot version / string-count / capacity probes, then steady rotation.
        // Mark one-shot probes & cell cadence on dispatch so an unsupported opcode timing out never
        // starves realtime BASIC polling.
        if !didSendVersion && (uptime - connectedAtUptime) >= 0.5 {
            didSendVersion = true
            return start(Self.opVersion, Self.versionCommand)
        }
        if !didSendStringNum && (uptime - connectedAtUptime) >= 1.2 {
            didSendStringNum = true
            return start(Self.opBatteryStringNum, Self.batteryStringNumCommand)
        }
        if !didSendCapacityInfo && (uptime - connectedAtUptime) >= 1.6 {
            didSendCapacityInfo = true
            return start(Self.opCapacityInfo, Self.capacityInfoCommand)
        }
        if (uptime - (lastCellUptime ?? connectedAtUptime)) >= Self.cellPollIntervalSec {
            lastCellUptime = uptime
            return start(Self.opCell, Self.cellCommand)
        }
        if (uptime - (lastBasicUptime ?? connectedAtUptime)) >= basicInterval {
            return start(Self.opBasic, Self.basicCommand)
        }
        return nil
    }

    // MARK: - Ingest

    public func ingestNotification(
        _ chunk: Data,
        into telemetry: inout BMSTelemetry,
        now: Date,
        uptime: TimeInterval
    ) -> BMSDecodeResult {
        var result = BMSDecodeResult()
        guard !chunk.isEmpty else { return result }
        frameBuffer.append(contentsOf: chunk)

        while true {
            guard let magicStart = indexOfMagic(in: frameBuffer, from: 0) else {
                // Keep a possible partial magic prefix, drop everything else.
                let keep = Swift.min(2, frameBuffer.count)
                let drop = frameBuffer.count - keep
                if drop > 0 {
                    frameBuffer.removeFirst(drop)
                    result.droppedBytes += drop
                }
                break
            }
            if magicStart > 0 {
                frameBuffer.removeFirst(magicStart)
                result.droppedBytes += magicStart
            }
            guard frameBuffer.count >= Self.headerLength else { break }

            let payloadLength = Int(frameBuffer[8]) << 8 | Int(frameBuffer[9])
            guard payloadLength <= Self.maxPayloadLength else {
                frameBuffer.removeFirst(1)
                result.droppedBytes += 1
                continue
            }
            // Real replies from LDEMO-series meters put the `0D 0A` trailer somewhere in a small
            // window past the request layout, and the checksum may sit at `len + 10` or `len + 12`.
            // Prefer the checksum-verified candidate, then any layout that is not `len + 14`
            // (a `len + 14` frame with a bad checksum is a corrupt packet and stays rejected).
            let baseLength = Self.headerLength + payloadLength + Self.checksumLength + Self.trailer.count
            var trailerCandidates: [Int] = []
            for candidate in baseLength...(baseLength + Self.replyScanExtra) {
                guard frameBuffer.count >= candidate else { break }
                if frameBuffer[candidate - 2] == 0x0D && frameBuffer[candidate - 1] == 0x0A {
                    trailerCandidates.append(candidate)
                }
            }

            var totalLength = -1
            var checksumVerified = false
            let headerPlusPayload = Self.headerLength + payloadLength
            var baseSum = 0
            if frameBuffer.count >= headerPlusPayload {
                for index in 0..<headerPlusPayload { baseSum = (baseSum + Int(frameBuffer[index])) & 0xFFFF }
            }
            for candidate in trailerCandidates {
                let trailerStart = candidate - Self.trailer.count
                // 1) Standard checksum at `len + 10` covering `0 ..< len + 10`.
                if headerPlusPayload + Self.checksumLength <= trailerStart {
                    let wireAtPayloadEnd = Int(frameBuffer[headerPlusPayload]) << 8 | Int(frameBuffer[headerPlusPayload + 1])
                    if baseSum == wireAtPayloadEnd {
                        totalLength = candidate
                        checksumVerified = true
                        break
                    }
                }
                // 2) Vendor `Vu = 16` layout: checksum at `candidate - 4` (`trailerStart - 2`),
                //    matching either `sum(0 ..< len + 10)` or `sum(0 ..< trailerStart - 2)`.
                let tailChecksumOffset = trailerStart - Self.checksumLength
                if tailChecksumOffset > headerPlusPayload && tailChecksumOffset + Self.checksumLength <= trailerStart {
                    let wireAtTail = Int(frameBuffer[tailChecksumOffset]) << 8 | Int(frameBuffer[tailChecksumOffset + 1])
                    if baseSum == wireAtTail {
                        totalLength = candidate
                        checksumVerified = true
                        break
                    }
                    var extendedSum = baseSum
                    for index in headerPlusPayload..<tailChecksumOffset {
                        extendedSum = (extendedSum + Int(frameBuffer[index])) & 0xFFFF
                    }
                    if extendedSum == wireAtTail {
                        totalLength = candidate
                        checksumVerified = true
                        break
                    }
                }
            }
            if totalLength < 0,
               frameBuffer[3] == Self.srcBms,
               frameBuffer[4] == Self.srcApp,
               frameBuffer[5] == Self.rwRead {
                totalLength = trailerCandidates.first { $0 != baseLength } ?? -1
            }

            guard totalLength > 0 else {
                // Wait only until the shortest padded layout could be complete.
                guard frameBuffer.count >= baseLength + Self.replyPaddingLength else { break }
                if unparsedSamples < Self.maxUnparsedSamples {
                    unparsedSamples += 1
                    result.diagnosticMessage = describeUnparsedFrame(payloadLength: payloadLength, baseLength: baseLength)
                }
                frameBuffer.removeFirst(1)
                result.droppedBytes += 1
                continue
            }

            if !checksumVerified, fallbackAcceptedSamples < Self.maxUnparsedSamples {
                fallbackAcceptedSamples += 1
                let tail = (max(0, totalLength - 10)..<(totalLength - 2))
                    .map { String(format: "%02X", frameBuffer[$0]) }.joined(separator: " ")
                result.diagnosticMessage = "[LSD] 校验规则未定，已按尾部 \(totalLength) 接受 \(payloadLength) 字节负载（尾标前 8B: \(tail)）"
            }

            let frame = Array(frameBuffer[0..<totalLength])
            frameBuffer.removeFirst(totalLength)

            let src = frame[3], dst = frame[4], rw = frame[5]
            let opcode = UInt16(frame[6]) << 8 | UInt16(frame[7])
            guard src == Self.srcBms, dst == Self.srcApp, rw == Self.rwRead else {
                // Structurally valid but not an App-directed read reply (e.g. the app's own echo).
                continue
            }
            let payload = Array(frame[Self.headerLength..<(Self.headerLength + payloadLength)])
            apply(opcode: opcode, payload: payload, into: &telemetry, now: now, uptime: uptime, result: &result)
        }

        if frameBuffer.count > 1024 {
            let drop = frameBuffer.count - 256
            frameBuffer.removeFirst(drop)
            result.droppedBytes += drop
        }
        return result
    }

    /// Full-frame dump used when a reply cannot be delimited/verified, so the wire truth is logged.
    private func describeUnparsedFrame(payloadLength: Int, baseLength: Int) -> String {
        let limit = Swift.min(frameBuffer.count, 160)
        let hex = frameBuffer.prefix(limit).map { String(format: "%02X", $0) }.joined(separator: " ")
        let trailers = (baseLength...(baseLength + Self.replyScanExtra)).filter { candidate in
            candidate <= frameBuffer.count &&
                frameBuffer[candidate - 2] == 0x0D && frameBuffer[candidate - 1] == 0x0A
        }
        let probes = [Self.headerLength + payloadLength, Self.headerLength + payloadLength + 2]
            .filter { $0 + 1 < frameBuffer.count }
            .map { offset -> String in
                var sum = 0
                for index in 0..<offset { sum = (sum + Int(frameBuffer[index])) & 0xFFFF }
                let wire = Int(frameBuffer[offset]) << 8 | Int(frameBuffer[offset + 1])
                return String(format: "sum@%d=0x%04X wire=0x%04X", offset, sum, wire)
            }
            .joined(separator: " | ")
        return "[LSD] 无法定界 len=\(payloadLength) buf=\(frameBuffer.count) 尾标候选=\(trailers) | \(probes) | 前\(limit)B: \(hex)"
    }

    private func indexOfMagic(in buffer: [UInt8], from start: Int) -> Int? {
        guard buffer.count >= 3 else { return nil }
        var index = start
        while index + 2 < buffer.count {
            if buffer[index] == 0x4C, buffer[index + 1] == 0x53, buffer[index + 2] == 0x44 {
                return index
            }
            index += 1
        }
        return nil
    }

    private func apply(
        opcode: UInt16,
        payload: [UInt8],
        into telemetry: inout BMSTelemetry,
        now: Date,
        uptime: TimeInterval,
        result: inout BMSDecodeResult
    ) {
        switch opcode {
        case Self.opBasic:
            guard decodeBasic(payload, into: &telemetry, now: now, uptime: uptime) else { return }
            hasReceivedValidDataFrame = true
            lastBasicUptime = uptime
            result.validFrames += 1
            result.telemetryUpdated = true
            result.detectedKind = .lsd
            result.protocolLabel = telemetry.detectedProtocolLabel
            if pendingOpcode == Self.opBasic { pendingOpcode = nil }

        case Self.opCell:
            guard decodeCells(payload, into: &telemetry) else { return }
            lastCellUptime = uptime
            if hasReceivedValidDataFrame {
                result.telemetryUpdated = true
                result.detectedKind = .lsd
                result.protocolLabel = telemetry.detectedProtocolLabel
            }
            if pendingOpcode == Self.opCell { pendingOpcode = nil }

        case Self.opVersion:
            didSendVersion = true
            if let text = decodeString(payload), !text.isEmpty {
                telemetry.firmwareVersion = text
                if hasReceivedValidDataFrame { result.telemetryUpdated = true }
            }
            if pendingOpcode == Self.opVersion { pendingOpcode = nil }

        case Self.opBatteryStringNum:
            didSendStringNum = true
            if let count = readUInt8(payload, 0), count > 0, count <= 64 {
                declaredStringCount = Int(count)
                if telemetry.cellVoltagesVolts.isEmpty { telemetry.cellCount = Int(count) }
                if hasReceivedValidDataFrame { result.telemetryUpdated = true }
            }
            if pendingOpcode == Self.opBatteryStringNum { pendingOpcode = nil }

        case Self.opCapacityInfo:
            didSendCapacityInfo = true
            if let (pack, remaining) = decodeCapacityInfo(payload) {
                telemetry.designCapacityAh = pack
                if let remaining { telemetry.remainingCapacityAh = remaining }
                if hasReceivedValidDataFrame { result.telemetryUpdated = true }
            }
            if pendingOpcode == Self.opCapacityInfo { pendingOpcode = nil }

        default:
            break
        }
    }

    // MARK: - BASIC (0x0000) realtime payload

    /// Field map reverse-engineered from the vendor app's `packet-parser` BASIC branch.
    /// Offsets are absolute payload offsets, all multi-byte integers big-endian.
    private func decodeBasic(
        _ payload: [UInt8],
        into telemetry: inout BMSTelemetry,
        now: Date,
        uptime: TimeInterval
    ) -> Bool {
        guard payload.count >= 31 else { return false }
        guard let rawVoltage = readUInt16(payload, 0), let rawCurrent = readInt32(payload, 2) else { return false }

        let voltage = Double(rawVoltage) / 100.0
        guard voltage >= 0, voltage <= 200 else { return false }
        let current = Double(rawCurrent) / 1000.0

        telemetry.packVoltageVolts = voltage
        telemetry.currentAmps = current
        telemetry.socPercent = readUInt8(payload, 30).map { Swift.min(100, Swift.max(0, Int($0))) }

        // 0x000C string count is authoritative when the CELL reply has not arrived yet.
        if telemetry.cellCount == nil, let declared = declaredStringCount {
            telemetry.cellCount = declared
        }

        // MOS / work flags: byte at 12 (low 8 bits of the 16-bit field), bit0 charge, bit1 discharge.
        let mosByte = UInt8((readUInt16(payload, 12) ?? 0) & 0xFF)
        telemetry.chargeMosfetOn = (mosByte & 0x01) == 0x01
        telemetry.dischargeMosfetOn = (mosByte & 0x02) == 0x02

        let ambient = decodeTemperature(readUInt16(payload, 14))
        let cellTemp = decodeTemperature(readUInt16(payload, 16))
        let mosTemp = decodeTemperature(readUInt16(payload, 18))
        let pcbTemp = decodeTemperature(readUInt16(payload, 20))
        telemetry.mosfetTempC = mosTemp

        var temperatures: [Double] = []
        for value in [cellTemp, ambient, pcbTemp] {
            if let value { temperatures.append(value) }
        }
        // 16 NTC slots from offset 64; high 2 bits encode open/short/abnormal NTC status.
        for index in 0..<16 {
            guard let raw = readUInt16(payload, 64 + index * 2) else { break }
            guard raw != 0, raw != 0xFFFF else { continue }
            if let value = decodeTemperature(raw & 0x3FFF) { temperatures.append(value) }
        }
        if !temperatures.isEmpty { telemetry.temperaturesC = temperatures }

        telemetry.cycleCount = readUInt16(payload, 39).map { Int($0) }
        // Capacity is not taken from BASIC: the vendor app reads pack + remaining capacity from
        // the `0x000E` config read-back (`u16 * 10` mAh). Deriving it here would overwrite that
        // once-per-session value on every 300 ms poll.

        let protectBits = readUInt32(payload, 42) ?? 0
        let alarmProtectBits = protectBits & ~Self.protectBitCharging
        let errorBits = readUInt32(payload, 46) ?? 0
        let balanceBits = readUInt32(payload, 51) ?? 0
        telemetry.balancingActive = balanceBits != 0
        telemetry.faultCode = UInt64(errorBits)
        telemetry.faultSummary = errorBits != 0
            ? String(format: "故障码 0x%08X", errorBits)
            : (alarmProtectBits != 0 ? String(format: "保护 0x%08X", alarmProtectBits) : nil)

        telemetry.detectedKind = .lsd
        telemetry.detectedProtocolLabel = "里德计量器 (e管家 / 极核)"
        telemetry.lastUpdatedAt = now
        telemetry.lastUpdatedUptime = uptime
        telemetry.refreshDerivedMetrics()
        return true
    }

    /// CELL (0x0001): packed big-endian millivolts, two bytes per cell.
    private func decodeCells(_ payload: [UInt8], into telemetry: inout BMSTelemetry) -> Bool {
        guard payload.count >= 2 else { return false }
        var voltages: [Double] = []
        var index = 0
        while index + 1 < payload.count {
            let millivolts = Int(payload[index]) << 8 | Int(payload[index + 1])
            index += 2
            // 0x0000 marks a non-populated slot on some firmwares.
            if millivolts == 0 { continue }
            guard millivolts >= 500, millivolts <= 5000 else { continue }
            voltages.append(Double(millivolts) / 1000.0)
        }
        guard !voltages.isEmpty else { return false }
        telemetry.cellCount = voltages.count
        telemetry.cellVoltagesVolts = voltages
        telemetry.refreshDerivedMetrics()
        return true
    }

    // MARK: - Helpers

    /// `(raw - 2731) / 10` °C; `0x0000` and `0xFFFF` mean "no probe".
    public static func temperatureCelsius(fromRaw raw: UInt16) -> Double? {
        guard raw != 0, raw != 0xFFFF else { return nil }
        let tenths = Int(raw) - temperatureBiasTenthsKelvin
        let celsius = Double(tenths) / 10.0
        guard celsius >= -40, celsius <= 125 else { return nil }
        return celsius
    }

    private func decodeTemperature(_ raw: UInt16?) -> Double? {
        guard let raw else { return nil }
        return Self.temperatureCelsius(fromRaw: raw)
    }

    /// `0x000E` capacity read-back: `u16 * 10` mAh at offset 0 (pack) and 2 (remaining).
    /// The vendor app renders `mAh / 1000` Ah, e.g. `2300` -> 23 Ah, `1774` -> 17.74 Ah.
    private func decodeCapacityInfo(_ payload: [UInt8]) -> (Double, Double?)? {
        guard payload.count >= 4 else { return nil }
        func ampHours(_ raw: UInt16) -> Double? {
            guard raw > 0 else { return nil }
            let value = Double(raw) * 10.0 / 1000.0
            return (value >= 0.1 && value <= 1000) ? value : nil
        }
        guard let pack = ampHours(readUInt16(payload, 0) ?? 0) else { return nil }
        let remaining = ampHours(readUInt16(payload, 2) ?? 0)
        return (pack, remaining)
    }

    private func decodeString(_ payload: [UInt8]) -> String? {
        var bytes = payload
        if let zero = bytes.firstIndex(of: 0) { bytes = Array(bytes[0..<zero]) }
        guard !bytes.isEmpty else { return nil }
        guard let text = String(bytes: bytes, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && !$0.isNewline }) else { return nil }
        return trimmed
    }

    private func readUInt8(_ bytes: [UInt8], _ offset: Int) -> UInt8? {
        guard offset >= 0, offset + 1 <= bytes.count else { return nil }
        return bytes[offset]
    }

    private func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }

    private func readInt32(_ bytes: [UInt8], _ offset: Int) -> Int32? {
        guard let raw = readUInt32(bytes, offset) else { return nil }
        return Int32(bitPattern: raw)
    }
}
