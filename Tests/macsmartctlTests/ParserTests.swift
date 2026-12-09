// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import XCTest
@testable import macsmartctl

/// A fake enclosure: answers each SCSI command from a table keyed by the CDB's first bytes.
final class FakeTransport: SCSITransport {
    var log = [[UInt8]]()
    var handler: ([UInt8], [UInt8]?) -> SCSIResult = { _, _ in SCSIResult(status: 1) }
    func execute(cdb: [UInt8], dataIn: Int, dataOut: [UInt8]?, wantSense: Bool) throws -> SCSIResult {
        log.append(cdb)
        return handler(cdb, dataOut)
    }
}

func inquiryData() -> [UInt8] {
    var d = [UInt8](repeating: 0x20, count: 36)
    d.replaceSubrange(8..<15, with: Array("SABRENT".utf8))
    return d
}

func nvmeIdentifyData() -> [UInt8] {
    var id = [UInt8](repeating: 0, count: 4096)
    func put(_ s: String, _ r: Range<Int>) {
        let padded = Array(s.utf8) + [UInt8](repeating: 0x20, count: r.count - s.utf8.count)
        id.replaceSubrange(r, with: padded)
    }
    put("SN123", 4..<24)
    put("Test NVMe 1TB", 24..<64)
    put("FW1.0", 64..<72)
    return id
}

func nvmeLog(warning: UInt8 = 0, used: UInt8 = 3, mediaErrors: UInt8 = 0) -> [UInt8] {
    var log = [UInt8](repeating: 0, count: 512)
    log[0] = warning
    log[1] = 0x37; log[2] = 0x01            // 311 K = 38 C
    log[3] = 100; log[4] = 10; log[5] = used
    log[48] = 0x40; log[49] = 0x42; log[50] = 0x0f   // 1,000,000 units written = 512 GB
    log[128] = 0xe8; log[129] = 0x03        // 1000 hours
    log[160] = mediaErrors
    return log
}

func ataIdentifyData() -> [UInt8] {
    var id = [UInt8](repeating: 0, count: 512)
    func put(_ s: String, words: Range<Int>) {
        var bytes = Array(s.utf8) + [UInt8](repeating: 0x20, count: words.count * 2 - s.utf8.count)
        for i in stride(from: 0, to: bytes.count, by: 2) { bytes.swapAt(i, i + 1) }
        id.replaceSubrange((words.lowerBound * 2)..<(words.upperBound * 2), with: bytes)
    }
    put("WD-SERIAL1", words: 10..<20)
    put("01.01A01", words: 23..<27)
    put("WDC WD10EZEX-00BN5A0", words: 27..<47)
    id[164] = 0x01                          // word 82: SMART supported
    id[167] = 0x04                          // word 83 bit 10: 48-bit LBA
    let sectors: UInt64 = 1_953_525_168
    for i in 0..<8 { id[200 + i] = UInt8(truncatingIfNeeded: sectors >> (8 * UInt64(i))) }
    id[434] = 0x20; id[435] = 0x1c          // 7200 rpm
    return id
}

func ataTable(_ rows: [(id: UInt8, flags: UInt8, value: UInt8, worst: UInt8, raw: UInt64)]) -> [UInt8] {
    var d = [UInt8](repeating: 0, count: 512)
    for (i, r) in rows.enumerated() {
        let o = 2 + i * 12
        d[o] = r.id; d[o + 1] = r.flags; d[o + 3] = r.value; d[o + 4] = r.worst
        for b in 0..<6 { d[o + 5 + b] = UInt8(truncatingIfNeeded: r.raw >> (8 * UInt64(b))) }
    }
    return d
}

func ataThresholds(_ rows: [(UInt8, UInt8)]) -> [UInt8] {
    var d = [UInt8](repeating: 0, count: 512)
    for (i, r) in rows.enumerated() { d[2 + i * 12] = r.0; d[3 + i * 12] = r.1 }
    return d
}

final class ParserTests: XCTestCase {
    func testNVMeHealthy() {
        var r = Report(device: "/dev/disk9")
        applyNVMe(identify: nvmeIdentifyData(), smartLog: nvmeLog(), to: &r)
        XCTAssertEqual(r.model, "Test NVMe 1TB")
        XCTAssertEqual(r.serial, "SN123")
        XCTAssertEqual(r.firmware, "FW1.0")
        XCTAssertEqual(r.health, .passed)
        XCTAssertEqual(r.nvme?.temperature, 38)
        XCTAssertEqual(r.nvme?.dataUnitsWritten, 1_000_000)
        XCTAssertEqual(r.nvme?.powerOnHours, 1000)
        XCTAssertEqual(r.nvme?.percentageUsed, 3)
        XCTAssertEqual(exitStatus(for: r), 0)
    }

    func testNVMeFailing() {
        var r = Report(device: "/dev/disk9")
        applyNVMe(identify: nvmeIdentifyData(), smartLog: nvmeLog(warning: 0x04), to: &r)
        XCTAssertEqual(r.health, .failed)
        XCTAssertEqual(exitStatus(for: r), ExitStatus.diskFailing)
        // Like smartctl, only the drive's own critical warning fails the drive.
        applyNVMe(identify: nvmeIdentifyData(), smartLog: nvmeLog(used: 101, mediaErrors: 2), to: &r)
        XCTAssertEqual(r.health, .passed)
    }

    func testATA() {
        let data = ataTable([(5, 0x33, 200, 200, 0), (9, 0x32, 90, 90, 12345),
                             (12, 0x32, 100, 100, 321), (194, 0x22, 110, 100, 0x002b_0011_0025),
                             (197, 0x32, 200, 200, 0)])
        let limits = ataThresholds([(5, 140), (9, 0), (12, 0), (194, 0), (197, 0)])
        var r = Report(device: "/dev/disk9")
        applyATA(identify: ataIdentifyData(), data: data, thresholds: limits, driveFailing: false, to: &r)
        XCTAssertEqual(r.model, "WDC WD10EZEX-00BN5A0")
        XCTAssertEqual(r.serial, "WD-SERIAL1")
        XCTAssertEqual(r.firmware, "01.01A01")
        XCTAssertEqual(r.capacityBytes, 1_953_525_168 * 512)
        XCTAssertEqual(r.health, .passed)
        XCTAssertEqual(r.ata?.temperature, 37)
        XCTAssertEqual(r.ata?.powerOnHours, 12345)
        XCTAssertEqual(r.ata?.rotationRate, 7200)
        XCTAssertEqual(r.ata?.attributes.first?.name, "Reallocated_Sector_Ct")
        XCTAssertEqual(r.ata?.attributes[3].rawString, "37 (Min/Max 17/43)")
        XCTAssertEqual(exitStatus(for: r), 0)

        // With the drive's verdict hidden, a pre-fail attribute at its threshold fails it.
        var bad = Report(device: "/dev/disk9")
        applyATA(identify: ataIdentifyData(), data: ataTable([(5, 0x33, 140, 140, 900)]),
                 thresholds: limits, driveFailing: nil, to: &bad)
        XCTAssertEqual(bad.health, .failed)
        XCTAssertEqual(bad.ata?.attributes.first?.whenFailed, "FAILING_NOW")
        XCTAssertEqual(exitStatus(for: bad), ExitStatus.diskFailing | ExitStatus.prefailNow)

        // An attribute that recovered is reported as failed in the past.
        applyATA(identify: ataIdentifyData(), data: ataTable([(5, 0x33, 200, 130, 0)]),
                 thresholds: limits, driveFailing: false, to: &bad)
        XCTAssertEqual(bad.health, .passed)
        XCTAssertEqual(bad.ata?.attributes.first?.whenFailed, "In_the_past")
        XCTAssertEqual(exitStatus(for: bad), ExitStatus.failedBefore)
    }

    func testRealtekBridge() throws {
        let t = FakeTransport()
        t.handler = { cdb, _ in
            switch (cdb[0], cdb[3]) {
            case (0x12, _): return SCSIResult(data: inquiryData())
            case (0xe4, 0x06) where cdb[1] == 0x00 && cdb[2] == 0x10 && cdb[4] == 1:
                return SCSIResult(data: nvmeIdentifyData())
            case (0xe4, 0x02) where cdb[1] == 0x00 && cdb[2] == 0x02 && cdb[4] == 2:
                return SCSIResult(data: nvmeLog())
            default: return SCSIResult(status: 1)
            }
        }
        var disk = Disk(bsdName: "disk9", mediaName: "", sizeBytes: 256_060_514_304,
                        interconnect: "USB", location: "External", access: .usb)
        disk.usbVendorID = 0x0bda
        let r = try readThroughBridge(t, disk: disk, forced: nil) { _ in }
        XCTAssertTrue(r.isNVMe)
        XCTAssertEqual(r.deviceType, "sntrealtek")
        XCTAssertEqual(r.infoName, "/dev/disk9 [USB NVMe Realtek]")
        XCTAssertEqual(r.health, .passed)
    }

    func testSATBridgeWithStatus() throws {
        let t = FakeTransport()
        t.handler = { cdb, _ in
            guard cdb[0] != 0x12 else { return SCSIResult(data: inquiryData()) }
            guard cdb[0] == 0x85 else { return SCSIResult(status: 1) }
            switch (cdb[14], cdb[4]) {
            case (0xec, _): return SCSIResult(data: ataIdentifyData())
            case (0xb0, 0xd0): return SCSIResult(data: ataTable([(5, 0x33, 200, 200, 0)]))
            case (0xb0, 0xd1): return SCSIResult(data: ataThresholds([(5, 140)]))
            case (0xb0, 0xda):
                // Descriptor sense carrying the "threshold exceeded" signature.
                var sense = [UInt8](repeating: 0, count: 22)
                sense[0] = 0x72; sense[7] = 14; sense[8] = 0x09; sense[9] = 0x0c
                sense[17] = 0xf4; sense[19] = 0x2c
                return SCSIResult(status: 1, sense: sense)
            default: return SCSIResult(status: 1)
            }
        }
        var disk = Disk(bsdName: "disk9", mediaName: "", sizeBytes: 0,
                        interconnect: "USB", location: "External", access: .usb)
        disk.usbVendorID = 0x1234
        let r = try readThroughBridge(t, disk: disk, forced: nil) { _ in }
        XCTAssertEqual(r.deviceType, "sat")
        XCTAssertEqual(r.ata?.driveFailing, true)
        XCTAssertEqual(r.health, .failed)
    }

    func testUnknownBridgeFails() {
        let t = FakeTransport()
        t.handler = { cdb, _ in cdb[0] == 0x12 ? SCSIResult(data: inquiryData()) : SCSIResult(status: 1) }
        let disk = Disk(bsdName: "disk9", mediaName: "", sizeBytes: 0,
                        interconnect: "USB", location: "External", access: .usb)
        XCTAssertThrowsError(try readThroughBridge(t, disk: disk, forced: nil) { _ in })
    }

    func testFormatting() {
        XCTAssertEqual(capacityString(256_060_514_304), "256 GB")
        XCTAssertEqual(capacityString(1_000_204_886_016), "1.00 TB")
        XCTAssertEqual(capacityString(390_564_692_480_000), "390 TB")
        XCTAssertEqual(withCommas(1_728_472_502), "1,728,472,502")
        XCTAssertEqual(normalizeDiskName("/dev/rdisk8s2"), "disk8")
        XCTAssertEqual(normalizeDiskName("disk12"), "disk12")
        XCTAssertNil(normalizeDiskName("sda"))
    }
}
