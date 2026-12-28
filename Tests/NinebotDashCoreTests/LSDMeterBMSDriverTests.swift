// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if canImport(XCTest)
import XCTest
@testable import NinebotDashCore

/// Fixtures mirror the `LSD` wire contract recovered from the vendor `e管家` bundle
/// (`bluetooth/packet-parser.ts`, `utils/ble-packet-helper.ts`).
///
/// 1:1 Swift port of `LSDMeterBMSDriverTest.kt`.
final class LSDMeterBMSDriverTests: XCTestCase {

    // MARK: - Frame builders

    private static func lsdFrame(
        opcode: UInt16,
        payload: [UInt8],
        src: UInt8 = 0x0D,
        dst: UInt8 = 0x0A,
        rw: UInt8 = 0x00,
        corruptChecksum: Bool = false
    ) -> Data {
        var frame: [UInt8] = [
            0x4C, 0x53, 0x44,
            src, dst, rw,
            UInt8((opcode >> 8) & 0xFF), UInt8(opcode & 0xFF),
            UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)
        ]
        frame.append(contentsOf: payload)
        var sum = 0
        for byte in frame { sum = (sum + Int(byte)) & 0xFFFF }
        if corruptChecksum { sum = (sum + 1) & 0xFFFF }
        frame.append(UInt8((sum >> 8) & 0xFF))
        frame.append(UInt8(sum & 0xFF))
        frame.append(0x0D)
        frame.append(0x0A)
        return Data(frame)
    }

    private static func put16(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt16) {
        bytes[offset] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 1] = UInt8(value & 0xFF)
    }

    private static func put32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8((value >> 24) & 0xFF)
        bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 3] = UInt8(value & 0xFF)
    }

    /// Builds a 104-byte BASIC (0x0000) payload using the offsets recovered from the vendor parser.
    private static func basicPayload(
        millivolts: UInt16 = 4820,
        milliamps: Int32 = -5500,
        soc: UInt8 = 78,
        remainingTenthsAh: UInt32 = 520,
        designRaw: UInt32 = 2000,
        cycles: UInt16 = 123,
        mosByte: UInt8 = 0x03,
        protectBits: UInt32 = 0,
        errorBits: UInt32 = 0,
        balanceBits: UInt32 = 0
    ) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: 104)
        put16(&payload, 0, millivolts)
        put32(&payload, 2, UInt32(bitPattern: milliamps))
        payload[11] = 0x40
        put16(&payload, 12, UInt16(mosByte))
        put16(&payload, 14, 2981)   // ambient 25.0 °C
        put16(&payload, 16, 3001)   // cell 27.0 °C
        put16(&payload, 18, 3051)   // MOS 32.0 °C
        put16(&payload, 20, 2951)   // PCB 22.0 °C
        put16(&payload, 22, 0)
        put16(&payload, 28, UInt16(bitPattern: Int16(-265)))
        payload[30] = soc
        put32(&payload, 31, remainingTenthsAh)
        put32(&payload, 35, designRaw)
        put16(&payload, 39, cycles)
        payload[41] = 98
        put32(&payload, 42, protectBits)
        put32(&payload, 46, errorBits)
        payload[50] = 2
        put32(&payload, 51, balanceBits)
        payload[55] = 0
        put32(&payload, 56, 0)
        put32(&payload, 60, 0)
        put16(&payload, 64, 2981)     // NTC1 25.0 °C
        put16(&payload, 66, 0xFFFF)   // NTC2 unconnected
        put32(&payload, 96, 0)
        return payload
    }

    /// Replies may carry two extra bytes between checksum and trailer (vendor `Vu = 16`).
    private static func paddedReply(_ frame: Data) -> Data {
        var out: [UInt8] = []
        let bytes = [UInt8](frame)
        for (index, byte) in bytes.enumerated() {
            if index == bytes.count - 2 {
                out.append(0)
                out.append(0)
            }
            out.append(byte)
        }
        return Data(out)
    }

    private static func driverWithHandshake() -> (LSDMeterBMSDriver, BMSTelemetry) {
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()
        return (driver, BMSTelemetry())
    }

    // MARK: - Request frames

    func testReadFramesAreByteExactAgainstVendorHex() {
        // Hex captured from the vendor bundle constant table (`am.BASIC_INFO` … `BATTERY_STRING_NUM_INFO`).
        XCTAssertEqual(LSDMeterBMSDriver.basicCommand.hexString, "4C53440A0D000000000000FA0D0A")
        XCTAssertEqual(LSDMeterBMSDriver.cellCommand.hexString, "4C53440A0D000001000000FB0D0A")
        XCTAssertEqual(LSDMeterBMSDriver.versionCommand.hexString, "4C53440A0D000003000000FD0D0A")
        XCTAssertEqual(LSDMeterBMSDriver.batteryStringNumCommand.hexString, "4C53440A0D00000C000001060D0A")
        XCTAssertEqual(LSDMeterBMSDriver.capacityInfoCommand.hexString, "4C53440A0D00000E000001080D0A")
    }

    func testReadOnlyWhitelistRejectsWriteFrames() {
        for command in LSDMeterBMSDriver.allReadCommands {
            XCTAssertTrue(LSDMeterBMSDriver.isPermittedReadOnlyCommand(command))
        }
        // Same opcode but rw = 0x10 (WRITE) must never be whitelisted.
        var corrupted = [UInt8](LSDMeterBMSDriver.basicCommand)
        corrupted[5] = 0x10
        XCTAssertFalse(LSDMeterBMSDriver.isPermittedReadOnlyCommand(Data(corrupted)))
    }

    func testHandshakeSendsBasicQueryOnly() {
        let driver = LSDMeterBMSDriver()
        XCTAssertEqual(driver.initialHandshakeFrames(), [LSDMeterBMSDriver.basicCommand])
    }

    // MARK: - Decoding

    func testBasicRealtimeDecoding() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())

        let result = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 12.0)

        XCTAssertEqual(result.validFrames, 1)
        XCTAssertTrue(result.telemetryUpdated)
        XCTAssertEqual(result.detectedKind, .lsd)
        XCTAssertEqual(result.droppedBytes, 0)

        XCTAssertEqual(telemetry.packVoltageVolts ?? 0, 48.2, accuracy: 0.0001)
        XCTAssertEqual(telemetry.currentAmps ?? 0, -5.5, accuracy: 0.0001)
        XCTAssertEqual(telemetry.socPercent, 78)
        // Capacity is deliberately absent from BASIC: it arrives via `0x000E` only.
        XCTAssertNil(telemetry.remainingCapacityAh)
        XCTAssertNil(telemetry.designCapacityAh)
        XCTAssertEqual(telemetry.cycleCount, 123)
        XCTAssertEqual(telemetry.chargeMosfetOn, true)
        XCTAssertEqual(telemetry.dischargeMosfetOn, true)
        XCTAssertEqual(telemetry.mosfetTempC ?? 0, 32.0, accuracy: 0.0001)
        XCTAssertEqual(telemetry.faultCode, 0)

        // cell 27 °C, ambient 25 °C, PCB 22 °C, plus the single connected NTC (25 °C).
        XCTAssertEqual(telemetry.temperaturesC.count, 4)
        XCTAssertTrue(telemetry.temperaturesC.contains { abs($0 - 27.0) < 0.0001 })
        XCTAssertTrue(telemetry.temperaturesC.contains { abs($0 - 22.0) < 0.0001 })
        XCTAssertNil(telemetry.faultSummary)

        // Discharging at 48.2 V / -5.5 A must report positive discharge power.
        XCTAssertEqual(telemetry.dischargePowerWatts ?? 0, 48.2 * 5.5, accuracy: 0.01)
    }

    func testRegenCurrentStaysSignedAndPowerFlips() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let frame = Self.lsdFrame(
            opcode: LSDMeterBMSDriver.opBasic,
            payload: Self.basicPayload(milliamps: 12_000)
        )
        _ = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 5.0)

        XCTAssertEqual(telemetry.currentAmps ?? 0, 12.0, accuracy: 0.0001)
        // Charging current must produce negative discharge power (regen) in BMSTelemetry terms.
        XCTAssertEqual(telemetry.dischargePowerWatts ?? 0, -48.2 * 12.0, accuracy: 0.01)
    }

    func testFaultBitsAreSurfaced() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let frame = Self.lsdFrame(
            opcode: LSDMeterBMSDriver.opBasic,
            payload: Self.basicPayload(errorBits: 0x0000_0104)
        )
        _ = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 5.0)

        XCTAssertEqual(telemetry.faultCode, 0x0000_0104)
        XCTAssertNotNil(telemetry.faultSummary)
    }

    func testCellFrameDecoding() {
        let driver = LSDMeterBMSDriver()
        var payload: [UInt8] = []
        for index in 0..<16 {
            let mv = 3300 + index
            payload.append(UInt8(mv >> 8))
            payload.append(UInt8(mv & 0xFF))
        }
        var telemetry = BMSTelemetry()
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opCell, payload: payload)

        let result = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 3.0)

        // CELL alone never counts as a live frame (keeps AutoDetect from locking on metadata).
        XCTAssertEqual(result.validFrames, 0)
        XCTAssertEqual(telemetry.cellCount, 16)
        XCTAssertEqual(telemetry.cellVoltagesVolts.count, 16)
        XCTAssertEqual(telemetry.minCellVolts ?? 0, 3.300, accuracy: 0.0001)
        XCTAssertEqual(telemetry.maxCellVolts ?? 0, 3.315, accuracy: 0.0001)
        XCTAssertEqual(telemetry.deltaCellMillivolts, 15)
    }

    func testVersionFrameDecoding() {
        let driver = LSDMeterBMSDriver()
        var telemetry = BMSTelemetry()
        let payload = Array("V1.2.3".utf8) + [0x00]
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opVersion, payload: payload)

        _ = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 3.0)

        XCTAssertEqual(telemetry.firmwareVersion, "V1.2.3")
    }

    func testStringCountFrameSeedsCellCount() {
        let driver = LSDMeterBMSDriver()
        var telemetry = BMSTelemetry()
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBatteryStringNum, payload: [16])

        _ = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 3.0)

        XCTAssertEqual(telemetry.cellCount, 16)
    }

    // MARK: - Robustness

    func testFragmentedNotificationReassembles() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())
        let bytes = [UInt8](frame)

        let first = driver.ingestNotification(Data(bytes.prefix(9)), into: &telemetry, now: Date(), uptime: 1.0)
        XCTAssertEqual(first.validFrames, 0)
        XCTAssertEqual(first.droppedBytes, 0)

        let second = driver.ingestNotification(Data(bytes.suffix(from: 9)), into: &telemetry, now: Date(), uptime: 1.1)
        XCTAssertEqual(second.validFrames, 1)
        XCTAssertEqual(telemetry.socPercent, 78)
    }

    func testCorruptChecksumIsDroppedAndResyncs() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let bad = Self.lsdFrame(
            opcode: LSDMeterBMSDriver.opBasic,
            payload: Self.basicPayload(),
            corruptChecksum: true
        )
        let good = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())

        // Stream continues after the corrupt frame, so the padded-layout candidate can be ruled out.
        let badWithTail = bad + Data([0x11, 0x22, 0x33, 0x44])
        let badResult = driver.ingestNotification(badWithTail, into: &telemetry, now: Date(), uptime: 1.0)
        XCTAssertEqual(badResult.validFrames, 0)
        XCTAssertGreaterThan(badResult.droppedBytes, 0)
        XCTAssertNil(telemetry.packVoltageVolts)

        let goodResult = driver.ingestNotification(good, into: &telemetry, now: Date(), uptime: 1.2)
        XCTAssertEqual(goodResult.validFrames, 1)
        XCTAssertEqual(telemetry.packVoltageVolts ?? 0, 48.2, accuracy: 0.0001)
    }

    func testAppEchoFrameIsConsumedWithoutTelemetry() {
        let driver = LSDMeterBMSDriver()
        var telemetry = BMSTelemetry()
        // Same bytes the app itself writes (src APP -> dst BMS); a peer must not feed these into telemetry.
        let echo = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: [], src: 0x0A, dst: 0x0D)

        let result = driver.ingestNotification(echo, into: &telemetry, now: Date(), uptime: 1.0)

        XCTAssertEqual(result.validFrames, 0)
        XCTAssertEqual(result.droppedBytes, 0)
        XCTAssertNil(telemetry.packVoltageVolts)
    }

    func testGarbageBeforeMagicResyncs() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())
        let noisy = Data([0x00, 0x11, 0x22]) + frame

        let result = driver.ingestNotification(noisy, into: &telemetry, now: Date(), uptime: 1.0)

        XCTAssertEqual(result.validFrames, 1)
        XCTAssertEqual(result.droppedBytes, 3)
        XCTAssertEqual(telemetry.socPercent, 78)
    }

    // MARK: - Discovery

    func testNameMatchingAndConfidence() {
        XCTAssertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LM2209-1234"))
        XCTAssertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LM2375ABCD"))
        XCTAssertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("极核-LM2417"))
        XCTAssertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("BPT-METER"))
        // Real-world units advertise `LDEMO…` (e.g. `LDEMO200AC00000000`, 极核 AE5 meter, LDEMO series).
        XCTAssertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LDEMO200AC00000000"))
        XCTAssertTrue(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("ldemo200ac00000000"))
        XCTAssertFalse(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName(""))
        XCTAssertFalse(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("LMA123"))
        XCTAssertFalse(LSDMeterBMSDriver.looksLikeLSDMeterDeviceName("EM2APP-01"))

        let named = BLEDiscoveredDevice(
            id: "lsd-1",
            name: "LM2209-1234",
            rssi: -55,
            advertisesNUS: false,
            advertisedServiceUUIDs: ["FF00"]
        )
        XCTAssertGreaterThanOrEqual(LSDMeterBMSDriver().matchConfidence(for: named), 90)
        XCTAssertEqual(BMSDriverRegistry.inferKind(for: named)?.kind, .lsd)

        // A bare FF00 / FFE0 advertisement must not be claimed by this driver.
        let anonymous = BLEDiscoveredDevice(
            id: "lsd-2",
            name: "Unknown",
            rssi: -70,
            advertisesNUS: false,
            advertisedServiceUUIDs: ["FFE0"]
        )
        XCTAssertEqual(LSDMeterBMSDriver().matchConfidence(for: anonymous), 0)
    }

    func testProfileUUIDsCoverVendorBridges() {
        let profile = LSDMeterBMSDriver.bleProfileStatic
        XCTAssertEqual(profile.preferredServiceUUIDs.first, "FF00")
        XCTAssertTrue(profile.allCandidateServiceUUIDs.contains("FFE0"))
        XCTAssertTrue(profile.allCandidateServiceUUIDs.contains("FFF0"))
        XCTAssertTrue(profile.preferredNotifyUUIDs.contains("FF01"))
        XCTAssertTrue(profile.preferredNotifyUUIDs.contains("FFE1"))
        XCTAssertTrue(profile.preferredWriteUUIDs.contains("FF02"))
        XCTAssertTrue(profile.preferredWriteUUIDs.contains("FFE2"))
        XCTAssertFalse(profile.skipMtuRequest)
    }

    func testAutoDetectLocksOntoLSDRealtimeFrame() {
        let auto = AutoDetectBMSDriver()
        auto.onConnected(deviceName: "LDEMO200AC00000000", activeServiceUUID: "FF00")
        var telemetry = BMSTelemetry()
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())

        let result = auto.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 3.0)

        XCTAssertEqual(result.detectedKind, .lsd)
        XCTAssertEqual(result.validFrames, 1)
        XCTAssertEqual(telemetry.packVoltageVolts ?? 0, 48.2, accuracy: 0.0001)
    }

    // MARK: - Streaming sanity

    func testPollingCadenceSendsMetadataOnceAndPollsBasic() {
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()
        var telemetry = BMSTelemetry()
        let reply = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())
        _ = driver.ingestNotification(reply, into: &telemetry, now: Date(), uptime: 0.1)

        var sentOpcodes: [UInt16] = []
        var now = 0.2
        while now < 12.0 {
            let frames = driver.nextPollFrames(
                uptime: now,
                connectedAtUptime: 0,
                lastValidFrameUptime: 0.1,
                lastPollUptime: nil,
                pollIntervalSec: 0.5
            )
            for frame in frames {
                let bytes = [UInt8](frame)
                let op = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
                sentOpcodes.append(op)
                let payload: [UInt8]
                switch op {
                case LSDMeterBMSDriver.opVersion: payload = Array("V9.9.9".utf8)
                case LSDMeterBMSDriver.opCell: payload = [0x0C, 0xE4, 0x0C, 0xE4]
                case LSDMeterBMSDriver.opBatteryStringNum: payload = [16]
                case LSDMeterBMSDriver.opCapacityInfo: payload = [0x08, 0xFC, 0x06, 0xEE]
                default: payload = Self.basicPayload()
                }
                let replyFrame = Self.lsdFrame(opcode: op, payload: payload)
                _ = driver.ingestNotification(replyFrame, into: &telemetry, now: Date(), uptime: now + 0.05)
            }
            now += 0.25
        }

        XCTAssertGreaterThan(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opBasic }.count, 3)
        XCTAssertTrue(sentOpcodes.contains(LSDMeterBMSDriver.opCell))
        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opVersion }.count, 1)
        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opBatteryStringNum }.count, 1)
        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opCapacityInfo }.count, 1)
    }

    func testPaddedReplyLayoutDecodesLikeVendorAssembler() {
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()
        var telemetry = BMSTelemetry()
        let padded = Self.paddedReply(Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload()))

        let result = driver.ingestNotification(padded, into: &telemetry, now: Date(), uptime: 3.5)

        XCTAssertEqual(result.validFrames, 1)
        XCTAssertEqual(telemetry.packVoltageVolts ?? 0, 48.2, accuracy: 0.0001)
    }

    func testCorruptFrameIsDroppedWithHexDiagnostics() {
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()
        var telemetry = BMSTelemetry()
        let corrupt = Self.lsdFrame(
            opcode: LSDMeterBMSDriver.opBasic,
            payload: Self.basicPayload(),
            corruptChecksum: true
        ) + Data([0x11, 0x22, 0x33, 0x44])

        let result = driver.ingestNotification(corrupt, into: &telemetry, now: Date(), uptime: 3.5)

        XCTAssertNil(telemetry.packVoltageVolts)
        XCTAssertEqual(result.validFrames, 0)
        XCTAssertGreaterThan(result.droppedBytes, 0)
        XCTAssertTrue(result.diagnosticMessage?.contains("无法定界") == true)
    }

    // MARK: - Capacity (0x000E)

    func testCapacityInfoMatchesVendorScreen() {
        // Ground truth from the vendor app: 23 Ah pack, 17.74 Ah remaining.
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()
        var telemetry = BMSTelemetry()
        let frame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opCapacityInfo, payload: [0x08, 0xFC, 0x06, 0xEE])

        _ = driver.ingestNotification(frame, into: &telemetry, now: Date(), uptime: 2.0)

        XCTAssertEqual(telemetry.designCapacityAh ?? 0, 23.0, accuracy: 0.0001)
        XCTAssertEqual(telemetry.remainingCapacityAh ?? 0, 17.74, accuracy: 0.0001)
    }

    func testCapacityInfoIgnoresShortOrZeroPayload() {
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()

        var short = BMSTelemetry()
        let shortFrame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opCapacityInfo, payload: [0x08, 0xFC])
        _ = driver.ingestNotification(shortFrame, into: &short, now: Date(), uptime: 2.0)
        XCTAssertNil(short.designCapacityAh)

        var zero = BMSTelemetry()
        let zeroFrame = Self.lsdFrame(opcode: LSDMeterBMSDriver.opCapacityInfo, payload: [0, 0, 0, 0])
        _ = driver.ingestNotification(zeroFrame, into: &zero, now: Date(), uptime: 2.0)
        XCTAssertNil(zero.designCapacityAh)
    }

    func testMetadataAndCellTimeoutNeverStarveBasicPolling() {
        let driver = LSDMeterBMSDriver()
        _ = driver.initialHandshakeFrames()
        var telemetry = BMSTelemetry()
        let reply = Self.lsdFrame(opcode: LSDMeterBMSDriver.opBasic, payload: Self.basicPayload())
        _ = driver.ingestNotification(reply, into: &telemetry, now: Date(), uptime: 0.1)

        var sentOpcodes: [UInt16] = []
        var lastValid: TimeInterval = 0.1
        var now = 0.2
        while now < 15.0 {
            let frames = driver.nextPollFrames(
                uptime: now,
                connectedAtUptime: 0,
                lastValidFrameUptime: lastValid,
                lastPollUptime: nil,
                pollIntervalSec: 0.5
            )
            for frame in frames {
                let bytes = [UInt8](frame)
                let op = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
                sentOpcodes.append(op)
                // Simulate a pure coulomb meter that only replies to BASIC (never to VERSION/STRING/CAPACITY/CELL).
                if op == LSDMeterBMSDriver.opBasic {
                    let basicReply = Self.lsdFrame(opcode: op, payload: Self.basicPayload())
                    _ = driver.ingestNotification(basicReply, into: &telemetry, now: Date(), uptime: now + 0.05)
                    lastValid = now + 0.05
                }
            }
            now += 0.25
        }

        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opVersion }.count, 1)
        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opBatteryStringNum }.count, 1)
        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opCapacityInfo }.count, 1)
        XCTAssertEqual(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opCell }.count, 1)
        XCTAssertGreaterThan(sentOpcodes.filter { $0 == LSDMeterBMSDriver.opBasic }.count, 4)
    }

    func testChargingProtectBitDoesNotTriggerFaultSummary() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0

        let chargingOnly = Self.lsdFrame(
            opcode: LSDMeterBMSDriver.opBasic,
            payload: Self.basicPayload(protectBits: LSDMeterBMSDriver.protectBitCharging)
        )
        _ = driver.ingestNotification(chargingOnly, into: &telemetry, now: Date(), uptime: 2.0)
        XCTAssertNil(telemetry.faultSummary)

        let chargingPlusAlarm = Self.lsdFrame(
            opcode: LSDMeterBMSDriver.opBasic,
            payload: Self.basicPayload(protectBits: LSDMeterBMSDriver.protectBitCharging | 0x0000_0004)
        )
        _ = driver.ingestNotification(chargingPlusAlarm, into: &telemetry, now: Date(), uptime: 3.0)
        XCTAssertEqual(telemetry.faultSummary, "保护 0x00000004")
    }

    func testVendorVu16LayoutChecksumAtTailVerifiesCleanly() {
        let (driver, tel0) = Self.driverWithHandshake()
        var telemetry = tel0
        let payload = Self.basicPayload()
        var frame: [UInt8] = [
            0x4C, 0x53, 0x44,
            0x0D, 0x0A, 0x00,
            0x00, 0x00,
            UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)
        ]
        frame.append(contentsOf: payload)
        var baseSum = 0
        for b in frame { baseSum = (baseSum + Int(b)) & 0xFFFF }
        // 2 extra non-zero bytes before the checksum, then sum16(0 ..< 10 + len) at candidate - 4, then CRLF.
        frame.append(contentsOf: [0xAB, 0xCD])
        frame.append(UInt8((baseSum >> 8) & 0xFF))
        frame.append(UInt8(baseSum & 0xFF))
        frame.append(contentsOf: [0x0D, 0x0A])

        let result = driver.ingestNotification(Data(frame), into: &telemetry, now: Date(), uptime: 2.0)
        XCTAssertEqual(result.validFrames, 1)
        XCTAssertEqual(telemetry.packVoltageVolts ?? 0, 48.2, accuracy: 0.0001)
        XCTAssertNil(result.diagnosticMessage)
    }

    func testAutoDetectProfilePrefersFF00AndMtuForLSDDeviceName() {
        XCTAssertTrue(AutoDetectBMSDriver.bleProfileStatic.nameHintPrefixes.contains("LDEMO"))
        let auto = AutoDetectBMSDriver()
        let profile = auto.bleProfile(forDeviceNameHint: "LDEMO200AC00000000")
        XCTAssertEqual(profile.preferredServiceUUIDs.first, "FF00")
        XCTAssertEqual(profile.preferredNotifyUUIDs.first, "FF01")
        XCTAssertEqual(profile.preferredWriteUUIDs.first, "FF02")
        XCTAssertFalse(profile.skipMtuRequest)
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02X", $0) }.joined()
    }
}
#endif
