// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import Foundation

/// How a USB enclosure lets SMART commands through to the drive behind it.
enum Bridge: String, CaseIterable {
    case sat                // SATA drive, standard SCSI/ATA Translation pass-through
    case realtek = "sntrealtek"     // NVMe drive behind a Realtek RTL9210/9211/9220
    case asmedia = "sntasmedia"     // NVMe drive behind an ASMedia ASM2362/2364
    case jmicron = "sntjmicron"     // NVMe drive behind a JMicron JMS583/JMS586

    /// As smartctl shows it after the device name.
    var label: String {
        switch self {
        case .sat: return "SAT"
        case .realtek: return "USB NVMe Realtek"
        case .asmedia: return "USB NVMe ASMedia"
        case .jmicron: return "USB NVMe JMicron"
        }
    }

    /// The order in which to try the bridge protocols for a USB vendor ID.
    static func candidates(vendorID: Int) -> [Bridge] {
        switch vendorID {
        case 0x0bda: return [.realtek, .sat]             // RTL9210B also takes SATA drives
        case 0x174c: return [.sat, .asmedia]
        case 0x152d: return [.sat, .jmicron]
        default: return [.sat, .jmicron, .asmedia, .realtek]
        }
    }
}

struct Inquiry {
    var vendor = ""
    var product = ""
}

func inquiry(_ t: SCSITransport) throws -> Inquiry {
    let r = try t.read([0x12, 0, 0, 0, 36, 0], length: 36)
    guard r.ok, r.data.count >= 36 else { throw SmartError("The drive enclosure did not answer a SCSI INQUIRY") }
    return Inquiry(vendor: r.data.ascii(8..<16), product: r.data.ascii(16..<32))
}

// MARK: - NVMe behind a USB bridge

private let nvmeIdentify: UInt8 = 0x06
private let nvmeGetLogPage: UInt8 = 0x02

/// Sends one NVMe admin command (Identify Controller or Get Log Page) through
/// the bridge's vendor-specific SCSI command and returns the data.
private func nvmeAdmin(_ t: SCSITransport, bridge: Bridge, opcode: UInt8, nsid: UInt32,
                       cdw10: UInt32, length: Int) throws -> [UInt8]? {
    switch bridge {
    case .realtek:
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0xe4
        cdb[1] = UInt8(length & 0xff)
        cdb[2] = UInt8(length >> 8)
        cdb[3] = opcode
        cdb[4] = UInt8(cdw10 & 0xff)
        let r = try t.read(cdb, length: length)
        return r.ok && r.data.count == length ? r.data : nil

    case .asmedia:
        var cdb = [UInt8](repeating: 0, count: 16)
        cdb[0] = 0xe6
        cdb[1] = opcode
        cdb[3] = UInt8(cdw10 & 0xff)
        cdb[6] = UInt8((cdw10 >> 24) & 0xff)
        cdb[7] = UInt8((cdw10 >> 16) & 0xff)
        let r = try t.read(cdb, length: length)
        return r.ok && r.data.count == length ? r.data : nil

    case .jmicron:
        // Three steps: send the NVMe command, read the data, read the response.
        let admin: UInt8 = 0x80
        var command = [UInt8](repeating: 0, count: 512)
        func put(_ value: UInt32, word: Int) {
            for i in 0..<4 { command[word * 4 + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(i))) }
        }
        put(0x454d_564e, word: 0)       // "NVME"
        put(UInt32(opcode), word: 2)
        put(nsid, word: 3)
        put(cdw10, word: 12)
        var cdb: [UInt8] = [0xa1, admin | 0x0, 0, 0, 0x02, 0x00, 0, 0, 0, 0, 0, 0]
        guard try t.write(cdb, data: command).ok else { return nil }

        cdb = [0xa1, admin | 0x2, 0, UInt8(length >> 16), UInt8((length >> 8) & 0xff),
               UInt8(length & 0xff), 0, 0, 0, 0, 0, 0]
        let data = try t.read(cdb, length: length)
        guard data.ok, data.data.count == length else { return nil }

        cdb = [0xa1, admin | 0xf, 0, 0, 0x02, 0x00, 0, 0, 0, 0, 0, 0]
        let reply = try t.read(cdb, length: 512)
        guard reply.ok, reply.data.count == 512, reply.data.le32(0) == 0x454d_564e,
              reply.data.le32(20) >> 17 == 0 else { return nil }
        return data.data

    case .sat:
        return nil
    }
}

private func readNVMe(_ t: SCSITransport, bridge: Bridge, into report: inout Report) throws -> Bool {
    guard let identify = try nvmeAdmin(t, bridge: bridge, opcode: nvmeIdentify, nsid: 0,
                                       cdw10: 1, length: 4096),
          looksLikeNVMeIdentify(identify) else { return false }
    // Log page 2 (SMART / Health), 512 bytes = 128 dwords, zero-based count in the high half.
    guard let log = try nvmeAdmin(t, bridge: bridge, opcode: nvmeGetLogPage, nsid: 0xffff_ffff,
                                  cdw10: 0x02 | (127 << 16), length: 512) else {
        throw SmartError("The drive identified itself but would not return its SMART log")
    }
    applyNVMe(identify: identify, smartLog: log, to: &report)
    return true
}

// MARK: - SATA behind a USB bridge (SAT)

/// ATA PASS-THROUGH (16), PIO data-in, one 512-byte sector.
private func ataRead(_ t: SCSITransport, command: UInt8, feature: UInt8 = 0,
                     lbaMid: UInt8 = 0, lbaHigh: UInt8 = 0) throws -> [UInt8]? {
    var cdb = [UInt8](repeating: 0, count: 16)
    cdb[0] = 0x85
    cdb[1] = 4 << 1         // protocol: PIO data-in
    cdb[2] = 0x0e           // from device, length in sector count, in blocks
    cdb[4] = feature
    cdb[6] = 1              // sector count
    cdb[10] = lbaMid
    cdb[12] = lbaHigh
    cdb[14] = command
    let r = try t.read(cdb, length: 512)
    return r.ok && r.data.count == 512 ? r.data : nil
}

/// SMART RETURN STATUS: the drive answers through the LBA registers, which
/// come back in the sense data. Returns nil if the bridge does not pass them on.
private func ataReturnStatus(_ t: SCSITransport) throws -> Bool? {
    var cdb = [UInt8](repeating: 0, count: 16)
    cdb[0] = 0x85
    cdb[1] = 3 << 1         // protocol: non-data
    cdb[2] = 0x20           // CK_COND: always return the registers
    cdb[4] = 0xda
    cdb[10] = 0x4f
    cdb[12] = 0xc2
    cdb[14] = 0xb0
    let r = try t.execute(cdb: cdb, dataIn: 0, dataOut: nil, wantSense: true)
    let s = r.sense
    var mid: UInt8?, high: UInt8?
    if s.count >= 22, s[0] & 0x7f == 0x72 || s[0] & 0x7f == 0x73 {
        // Descriptor format: look for the ATA Status Return descriptor (0x09).
        var o = 8
        while o + 2 <= s.count {
            if s[o] == 0x09, o + 14 <= s.count {
                mid = s[o + 9]
                high = s[o + 11]
                break
            }
            o += 2 + Int(s[o + 1])
        }
    } else if s.count >= 12, s[0] & 0x7f == 0x70 || s[0] & 0x7f == 0x71 {
        // Fixed format: the registers are in the command-specific bytes.
        mid = s[10]
        high = s[11]
    }
    switch (mid, high) {
    case (0x4f, 0xc2): return false
    case (0xf4, 0x2c): return true
    default: return nil
    }
}

private func readSAT(_ t: SCSITransport, into report: inout Report) throws -> Bool {
    guard let identify = try ataRead(t, command: 0xec), looksLikeATAIdentify(identify) else {
        return false
    }
    // Words 82/85: SMART supported / enabled.
    guard identify.le16(164) & 0x0001 != 0 else {
        throw SmartError("SMART support is: Unavailable - device lacks SMART capability.")
    }
    guard let data = try ataRead(t, command: 0xb0, feature: 0xd0, lbaMid: 0x4f, lbaHigh: 0xc2) else {
        throw SmartError("The drive identified itself but would not return its SMART data (SMART may be switched off)")
    }
    let thresholds = try ataRead(t, command: 0xb0, feature: 0xd1, lbaMid: 0x4f, lbaHigh: 0xc2)
        ?? [UInt8](repeating: 0, count: 512)
    let failing = try? ataReturnStatus(t)
    applyATA(identify: identify, data: data, thresholds: thresholds,
             driveFailing: failing ?? nil, to: &report)
    return true
}

// MARK: - Entry point

/// Works out what kind of drive is behind the bridge and reads its SMART data.
func readThroughBridge(_ t: SCSITransport, disk: Disk, forced: Bridge?,
                       note: (String) -> Void) throws -> Report {
    var report = Report(device: "/dev/" + disk.bsdName)
    report.capacityBytes = disk.sizeBytes

    let inq = try inquiry(t)
    note("INQUIRY: [\([inq.vendor, inq.product].filter { !$0.isEmpty }.joined(separator: " "))]")

    let order = forced.map { [$0] } ?? Bridge.candidates(vendorID: disk.usbVendorID)
    for bridge in order {
        note("Trying -d \(bridge.rawValue)")
        let found: Bool
        do {
            found = bridge == .sat ? try readSAT(t, into: &report)
                                   : try readNVMe(t, bridge: bridge, into: &report)
        } catch let error as SmartError where forced == nil && bridge != order.last {
            // A transport hiccup on a protocol the bridge does not speak; try the next.
            note("  \(error.description)")
            continue
        }
        if found {
            report.deviceType = bridge.rawValue
            report.infoName = "\(report.device) [\(bridge.label)]"
            return report
        }
    }
    let id = String(format: "0x%04x:0x%04x", disk.usbVendorID, disk.usbProductID)
    throw SmartError("Unknown USB bridge [\(id)], or the bridge does not pass SMART commands through"
        + (forced == nil ? "" : " with -d \(order[0].rawValue)"))
}
