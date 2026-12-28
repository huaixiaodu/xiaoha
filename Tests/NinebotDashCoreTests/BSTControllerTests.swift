// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation
import XCTest
@testable import NinebotDashCore

final class BSTControllerTests: XCTestCase {
    private var config: ExternalControllerConfig {
        ExternalControllerConfig(enabled: true, kind: .bst, deviceNameHint: "BST-01B1")
    }
    // Captured btsnoop_hci.log #7950; six readings match the supplied monitoring-page video.
    private let golden = hex("55 e0 02 00 00 00 30 b2 8d 93 01 3c 79 1e 44 1f f3 9c 42 82 d6 e7 40 44 fc b3 40 00 00 00 00 00 00 80 41 00 00 00 00 0a 37 a6 3f 00 00 00 00 00 00 01 00 c2 22 3c 42 3d")

    func testGoldenSampleWithCapturedOuterChecksum() throws {
        let frame = validGolden()
        XCTAssertTrue(BSTChecksum.isValidReply(Array(frame)))
        var telemetry = ExternalControllerTelemetry()
        let result = ingest(BSTControllerDriver(), frame, into: &telemetry)
        XCTAssertEqual(result.validFrames, 1)
        XCTAssertTrue(result.speedUpdated && result.telemetryUpdated)
        XCTAssertFalse(result.autoParamsUpdated)
        XCTAssertEqual(try XCTUnwrap(telemetry.motorRpm), 633.894287109375, accuracy: 1e-6)
        XCTAssertEqual(telemetry.rawRpm, 634)
        XCTAssertEqual(try XCTUnwrap(telemetry.speedKmh), 47.03394317626953, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(telemetry.packVoltageVolts), 78.47484588623047, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(telemetry.lineCurrentAmps), 7.244935035705566, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(telemetry.phaseACurrentAmps), 5.624544143676758, accuracy: 1e-6)
        XCTAssertEqual(telemetry.controllerTempC, 16)
        XCTAssertNil(telemetry.gear)
        XCTAssertNil(telemetry.brakeActive)
        XCTAssertNil(telemetry.faultFlags)
        XCTAssertNil(telemetry.motorTempC)
        XCTAssertNil(telemetry.batteryPercent)
        XCTAssertEqual(telemetry.lastSpeedUpdatedUptime, 10)
    }

    func testEverySplitBoundaryAndCoalescedFrames() throws {
        let frame = validGolden()
        for split in 1..<frame.count {
            let driver = BSTControllerDriver()
            var telemetry = ExternalControllerTelemetry()
            let first = ingest(driver, Data(frame.prefix(split)), into: &telemetry)
            XCTAssertEqual(first.validFrames, 0)
            XCTAssertNil(telemetry.speedKmh)
            let last = ingest(driver, Data(frame.dropFirst(split)), into: &telemetry)
            XCTAssertEqual(last.validFrames, 1, "split \(split)")
            XCTAssertEqual(try XCTUnwrap(telemetry.speedKmh), 47.03394317626953, accuracy: 1e-6)
        }
        let accumulator = BSTFrameAccumulator()
        let combined = accumulator.feed(ack() + frame + frame)
        XCTAssertEqual(combined.frames.count, 3)
        XCTAssertEqual(combined.droppedBytes, 0)
    }

    func testBadInnerCRCDoesNotRefreshExistingTelemetry() {
        let driver = BSTControllerDriver()
        var telemetry = ExternalControllerTelemetry()
        _ = ingest(driver, validGolden(), into: &telemetry)
        let old = telemetry
        var bad = Array(validGolden())
        bad[7 + 12] ^= 1
        bad[bad.count - 1] = BSTChecksum.sum8(bad, length: bad.count - 1)
        let result = ingest(driver, Data(bad), into: &telemetry)
        XCTAssertEqual(result.validFrames, 0)
        XCTAssertFalse(result.telemetryUpdated || result.speedUpdated)
        XCTAssertEqual(result.droppedBytes, bad.count)
        XCTAssertEqual(telemetry, old)
    }

    func testDirectSpeedCalibrationDoesNotCompoundOrResurrectOldData() throws {
        let driver = BSTControllerDriver()
        var telemetry = ExternalControllerTelemetry()
        _ = ingest(driver, validGolden(), into: &telemetry)
        var cfg = config
        cfg.wheelCircumferenceMeters = 3
        cfg.motorPolePairs = 1
        cfg.gearRatio = 20
        cfg.speedCalibrationFactor = 1.1
        for _ in 0..<4 { driver.recomputeDerivedMetrics(into: &telemetry, config: cfg) }
        XCTAssertEqual(try XCTUnwrap(telemetry.speedKmh), 47.03394317626953 * 1.1, accuracy: 1e-6)
        telemetry.clearLiveReadings()
        driver.recomputeDerivedMetrics(into: &telemetry, config: cfg)
        XCTAssertNil(telemetry.speedKmh)
        XCTAssertNil(telemetry.powerWatts)
    }

    func testAckDoesNotCountAsTelemetryAndHandshakeRetriesOnce() {
        let driver = BSTControllerDriver()
        var telemetry = ExternalControllerTelemetry()
        let result = ingest(driver, ack(), into: &telemetry)
        XCTAssertEqual(result.validFrames, 1)
        XCTAssertFalse(result.telemetryUpdated || result.speedUpdated)
        XCTAssertNil(telemetry.lastUpdatedAt)
        let initial = driver.initialReadOnlyFrames(config: config)
        XCTAssertEqual(initial.map(\.data), [BSTBLEConstants.handshakePacket, BSTBLEConstants.readRealtimePacket])
        XCTAssertEqual(initial[0].delayAfterMs, 200)
        XCTAssertNil(driver.makeReadOnlyKeepaliveIfNeeded(uptime: 10.1, connectedAtUptime: 10, lastValidFrameUptime: nil, lastKeepaliveUptime: nil))
        let retry = driver.nextReadOnlyFrames(uptime: 12, connectedAtUptime: 10, lastValidFrameUptime: nil, lastWriteUptime: 11.7, currentTelemetry: telemetry, config: config)
        XCTAssertEqual(retry.frames.count, 2)
        let poll = driver.nextReadOnlyFrames(uptime: 14, connectedAtUptime: 10, lastValidFrameUptime: nil, lastWriteUptime: 13.7, currentTelemetry: telemetry, config: config)
        XCTAssertEqual(poll.frames.map(\.data), [BSTBLEConstants.readRealtimePacket])
        driver.reset()
        let newSession = driver.nextReadOnlyFrames(uptime: 12, connectedAtUptime: 10, lastValidFrameUptime: nil, lastWriteUptime: 11.7, currentTelemetry: telemetry, config: config)
        XCTAssertEqual(newSession.frames.count, 2)
    }

    func testIndependentDiscoveryAndSavedKind() throws {
        let named = BLEDiscoveredDevice(id: "test", name: "BST-01B1", rssi: -50, advertisesNUS: false)
        let serviceOnly = BLEDiscoveredDevice(id: "test2", name: "未命名", rssi: -50, advertisesNUS: false,
            advertisedServiceUUIDs: [BSTBLEConstants.primaryServiceUUID.lowercased()], nameSource: .placeholder)
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: named), .bst)
        XCTAssertEqual(ExternalControllerRegistry.matchedKind(for: serviceOnly), .bst)
        XCTAssertTrue(ExternalControllerRegistry.makeDriver(for: .bst) is BSTControllerDriver)
        XCTAssertTrue(ExternalControllerRegistry.makeDriver(for: .spd) is SPDControllerDriver)
        let profile = ExternalControllerRegistry.profile(for: .bst)
        XCTAssertFalse(profile.allowAnyNotifyCharacteristicFallback)
        XCTAssertFalse(profile.allowAnyWriteCharacteristicFallback)
        XCTAssertTrue(ExternalControllerRegistry.profile(for: .spd).allowAnyWriteCharacteristicFallback)
        XCTAssertFalse(ExternalControllerKind.bst.usesWheelGeometryForSpeed)
        let data = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(ExternalControllerConfig.self, from: data).kind, .bst)
    }

    private func ingest(_ driver: BSTControllerDriver, _ frame: Data, into telemetry: inout ExternalControllerTelemetry) -> ControllerDecodeResult {
        driver.ingestNotification(frame, into: &telemetry, config: config, now: Date(timeIntervalSince1970: 1), uptime: 10)
    }

    private func validGolden() -> Data {
        golden
    }

    private func ack() -> Data {
        var bytes: [UInt8] = [0x55, 0x70, 2, 0, 0, 0, 3, 0xA5, 0x19, 0, 0x42, 0x42, 0x42, 0x42, 0x42]
        bytes.append(BSTChecksum.sum8(bytes))
        return Data(bytes)
    }
}

private func hex(_ value: String) -> Data {
    Data(value.split(whereSeparator: \.isWhitespace).map { UInt8($0, radix: 16)! })
}
