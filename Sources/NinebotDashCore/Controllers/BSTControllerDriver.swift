// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
// Added 2026-12-11: independent, capture-backed BST-01B1 read-only telemetry driver.

import Foundation

/// BlueStone/蓝石 BST protocol. Only captured handshake and realtime-read commands are emitted.
public enum BSTBLEConstants {
    public static let primaryServiceUUID = "00002760-08C2-11E1-9073-0E8AC72E1001"
    public static let primaryWriteUUID = "00002760-08C2-11E1-9073-0E8AC72E0001"
    public static let primaryNotifyUUID = "00002760-08C2-11E1-9073-0E8AC72E0002"
    public static let frameHead: UInt8 = 0x55
    public static let realtimePayloadBytes = 48
    public static let pollIntervalSec: TimeInterval = 0.20
    public static let handshakeRetrySec: TimeInterval = 2
    public static let protocolLabel = "蓝石控制器(SUM8/CRC32)"
    public static let handshakePacket = Data([0x55, 0x70, 0x06, 0, 0, 0, 8, 0x15, 0x19, 0, 0, 0, 0, 0, 0, 1])
    public static let readRealtimePacket = Data([0x55, 0x70, 0x06, 0, 0, 0, 8, 0x40, 1, 0, 0, 0, 0, 0, 0, 0x14])
}

/// Outer SUM8 includes padding; realtime payload starts with CRC32 of its other 44 bytes.
public enum BSTChecksum {
    public static func sum8(_ bytes: [UInt8], length: Int? = nil) -> UInt8 {
        let count = min(max(0, length ?? bytes.count), bytes.count)
        return bytes.prefix(count).reduce(UInt8(0)) { $0 &+ $1 }
    }

    public static func isReplyHeader(_ bytes: [UInt8], offset: Int = 0) -> Bool {
        guard offset >= 0, bytes.count - offset >= 7 else { return false }
        let family = bytes[offset + 1]
        let kind = bytes[offset + 2]
        return bytes[offset] == BSTBLEConstants.frameHead
            && ((family == 0x70 && kind == 0x02) || (family == 0xE0 && (2...3).contains(kind)))
            && bytes[offset + 3] == 0 && bytes[offset + 4] == 0 && bytes[offset + 5] == 0
    }

    public static func isValidReply(_ frame: [UInt8]) -> Bool {
        guard isReplyHeader(frame) else { return false }
        return frame.count == 8 + max(8, Int(frame[6]))
            && sum8(frame, length: frame.count - 1) == frame.last
    }

    public static func isValidRealtimePayload(_ payload: [UInt8]) -> Bool {
        guard payload.count == BSTBLEConstants.realtimePayloadBytes else { return false }
        // Standard reflected CRC32 (polynomial 0xEDB88320, init/final XOR 0xFFFFFFFF).
        var crc = UInt32.max
        for byte in payload.dropFirst(4) {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB88320 : 0)
            }
        }
        return (crc ^ UInt32.max) == u32LE(payload, offset: 0)
    }

    static func u32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// Bounded stream parser; an ATT notification is not an application-frame boundary.
public final class BSTFrameAccumulator {
    private let capacity: Int
    private var buffer: [UInt8] = []

    public init(maxBufferBytes: Int = 2048) {
        capacity = max(263, maxBufferBytes)
    }

    public func reset() { buffer.removeAll(keepingCapacity: true) }

    public func feed(_ chunk: Data) -> (frames: [[UInt8]], droppedBytes: Int) {
        guard !chunk.isEmpty else { return ([], 0) }
        buffer.append(contentsOf: chunk)
        var dropped = max(0, buffer.count - capacity)
        if dropped > 0 { buffer.removeFirst(dropped) }
        var frames: [[UInt8]] = []
        var position = 0
        while position < buffer.count {
            if buffer[position] != BSTBLEConstants.frameHead {
                position += 1
                dropped += 1
                continue
            }
            if buffer.count - position < 7 { break }
            if !BSTChecksum.isReplyHeader(buffer, offset: position) {
                position += 1
                dropped += 1
                continue
            }
            let size = 8 + max(8, Int(buffer[position + 6]))
            if buffer.count - position < size { break }
            let frame = Array(buffer[position..<(position + size)])
            if BSTChecksum.isValidReply(frame) {
                frames.append(frame)
                position += size
            } else {
                position += 1
                dropped += 1
            }
        }
        if position > 0 { buffer.removeFirst(position) }
        return (frames, dropped)
    }
}

/// Independent BST driver following the shared transport/client/telemetry boundary.
/// See docs/BST_CONTROLLER_DRIVER.md for captured fields and unsupported states.
public final class BSTControllerDriver: ExternalControllerDriver {
    public static let bleProfileStatic = ControllerBLEProfile(
        preferredServiceUUIDs: [BSTBLEConstants.primaryServiceUUID],
        preferredNotifyUUIDs: [BSTBLEConstants.primaryNotifyUUID],
        preferredWriteUUIDs: [BSTBLEConstants.primaryWriteUUID],
        nameHintPrefixes: ["BST-", "BST_", "蓝石"],
        skipMtuRequest: false,
        usesRandomAddressPerBoot: false,
        allowAnyNotifyCharacteristicFallback: false,
        allowAnyWriteCharacteristicFallback: false
    )
    public let kind: ExternalControllerKind = .bst
    public var bleProfile: ControllerBLEProfile { Self.bleProfileStatic }
    public let preferredTickIntervalSec: TimeInterval = 0.05
    public let extraHandshakeGraceSec: TimeInterval = 2
    public let supportsWriteModeAutoFlip = false

    private let accumulator = BSTFrameAccumulator()
    private var lastControllerSpeedKmh: Double?
    private var receivedRealtime = false
    private var handshakeRetried = false
    private var handshakeAckLogged = false
    private var protocolLogged = false

    public init() {}

    public func reset() {
        accumulator.reset()
        lastControllerSpeedKmh = nil
        receivedRealtime = false
        handshakeRetried = false
        handshakeAckLogged = false
        protocolLogged = false
    }

    public func matchesDiscoveredDevice(_ device: BLEDiscoveredDevice) -> Bool {
        if device.isNinebotCandidate { return false }
        if device.advertisedServiceUUIDs.contains(where: {
            $0.caseInsensitiveCompare(BSTBLEConstants.primaryServiceUUID) == .orderedSame
        }) { return true }
        if device.nameSource == .placeholder { return false }
        let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.range(of: "^BST[-_][A-Z0-9]+$", options: [.regularExpression, .caseInsensitive]) != nil
            || name.hasPrefix("蓝石")
    }

    public func initialReadOnlyFrames(config: ExternalControllerConfig) -> [ControllerOutboundFrame] {
        [
            ControllerOutboundFrame(data: BSTBLEConstants.handshakePacket, delayAfterMs: 200),
            ControllerOutboundFrame(data: BSTBLEConstants.readRealtimePacket)
        ]
    }

    public func makeReadOnlyKeepaliveIfNeeded(
        uptime: TimeInterval, connectedAtUptime: TimeInterval,
        lastValidFrameUptime: TimeInterval?, lastKeepaliveUptime: TimeInterval?
    ) -> Data? {
        let reference = lastKeepaliveUptime ?? connectedAtUptime
        if uptime - reference < BSTBLEConstants.pollIntervalSec - 0.005 { return nil }
        return BSTBLEConstants.readRealtimePacket
    }

    public func nextReadOnlyFrames(
        uptime: TimeInterval, connectedAtUptime: TimeInterval,
        lastValidFrameUptime: TimeInterval?, lastWriteUptime: TimeInterval?,
        currentTelemetry: ExternalControllerTelemetry, config: ExternalControllerConfig
    ) -> ControllerTickPlan {
        guard let poll = makeReadOnlyKeepaliveIfNeeded(
            uptime: uptime, connectedAtUptime: connectedAtUptime,
            lastValidFrameUptime: lastValidFrameUptime, lastKeepaliveUptime: lastWriteUptime
        ) else { return .none }
        if !receivedRealtime && !handshakeRetried && uptime - connectedAtUptime >= BSTBLEConstants.handshakeRetrySec {
            handshakeRetried = true
            return ControllerTickPlan(
                frames: initialReadOnlyFrames(config: config),
                diagnosticMessage: "蓝石暂未收到实时数据，重试握手与只读轮询"
            )
        }
        return ControllerTickPlan(frames: [ControllerOutboundFrame(data: poll)])
    }

    public func recomputeDerivedMetrics(into telemetry: inout ExternalControllerTelemetry, config: ExternalControllerConfig) {
        // Reapply calibration to ORIGINAL speed; do not compound or resurrect cleared readings.
        if telemetry.speedKmh != nil, let speed = lastControllerSpeedKmh {
            telemetry.speedKmh = speed * calibration(config)
        }
        if let volts = telemetry.packVoltageVolts, let amps = telemetry.lineCurrentAmps {
            let watts = volts * amps
            telemetry.powerWatts = watts
            telemetry.peakPowerWatts = max(telemetry.peakPowerWatts, watts)
            telemetry.peakRegenWatts = min(telemetry.peakRegenWatts, watts)
        }
    }

    public func ingestNotification(
        _ chunk: Data, into telemetry: inout ExternalControllerTelemetry,
        config: ExternalControllerConfig, now: Date, uptime: TimeInterval
    ) -> ControllerDecodeResult {
        let fed = accumulator.feed(chunk)
        var validFrames = 0
        var dropped = fed.droppedBytes
        var updated = false
        var diagnostic: String?
        for frame in fed.frames {
            let family = frame[1]
            let kind = frame[2]
            let length = Int(frame[6])
            let payload = Array(frame[7..<(7 + length)])
            if family == 0x70 && kind == 0x02 && payload == [0xA5, 0x19, 0] {
                validFrames += 1
                if !handshakeAckLogged {
                    handshakeAckLogged = true
                    diagnostic = "蓝石控制器握手已确认，等待实时遥测"
                }
                continue
            }
            // E0/02 also carries model/identifier replies of other lengths.
            guard family == 0xE0 && kind == 0x02 && length == BSTBLEConstants.realtimePayloadBytes else { continue }
            guard BSTChecksum.isValidRealtimePayload(payload) else {
                dropped += frame.count
                continue
            }
            let rpm = floatLE(payload, offset: 4)
            let volts = floatLE(payload, offset: 8)
            let amps = floatLE(payload, offset: 12)
            let phaseAmps = floatLE(payload, offset: 16)
            let mos = floatLE(payload, offset: 24)
            let speed = floatLE(payload, offset: 44)
            // Whole invalid samples are rejected without advancing telemetry freshness.
            guard [rpm, volts, amps, phaseAmps, mos, speed].allSatisfy({ $0.isFinite }),
                  (0...25_000).contains(rpm), (0...350).contains(speed), (10...320).contains(volts),
                  abs(amps) <= 1500, abs(phaseAmps) <= 3200, (-50...220).contains(mos) else {
                dropped += frame.count
                continue
            }
            validFrames += 1
            receivedRealtime = true
            lastControllerSpeedKmh = speed
            let watts = volts * amps
            telemetry.rawRpm = Int(rpm.rounded())
            telemetry.motorRpm = rpm
            telemetry.speedKmh = speed * calibration(config)
            telemetry.packVoltageVolts = volts
            telemetry.lineCurrentAmps = amps
            telemetry.phaseACurrentAmps = abs(phaseAmps)
            telemetry.phaseCCurrentAmps = nil
            telemetry.powerWatts = watts
            telemetry.peakPowerWatts = max(telemetry.peakPowerWatts, watts)
            telemetry.peakRegenWatts = min(telemetry.peakRegenWatts, watts)
            telemetry.controllerTempC = Int(mos.rounded())
            telemetry.motorTempC = nil
            telemetry.batteryPercent = nil
            telemetry.gear = nil
            telemetry.brakeActive = nil
            telemetry.faultFlags = nil
            telemetry.lastSpeedUpdatedAt = now
            telemetry.lastSpeedUpdatedUptime = uptime
            telemetry.lastUpdatedAt = now
            telemetry.detectedProtocolLabel = BSTBLEConstants.protocolLabel
            updated = true
            if !protocolLogged {
                protocolLogged = true
                diagnostic = "蓝石控制器实时协议已确认，使用控制器直接上报车速"
            }
        }
        return ControllerDecodeResult(
            validFrames: validFrames, droppedBytes: dropped,
            speedUpdated: updated, telemetryUpdated: updated,
            protocolLabel: updated ? BSTBLEConstants.protocolLabel : nil,
            diagnosticMessage: diagnostic
        )
    }

    private func floatLE(_ payload: [UInt8], offset: Int) -> Double {
        let value = Float(bitPattern: BSTChecksum.u32LE(payload, offset: offset))
        // Standstill raw bit patterns 30/2 are denormal float residuals, not state words.
        return abs(value) < Float.leastNormalMagnitude ? 0 : Double(value)
    }

    private func calibration(_ config: ExternalControllerConfig) -> Double {
        config.speedCalibrationFactor.isFinite ? min(max(config.speedCalibrationFactor, 0.70), 1.30) : 1
    }
}
