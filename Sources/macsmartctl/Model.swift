// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import Foundation

// MARK: - Report model

enum Health {
    case passed, failed, unknown
}

struct NVMeInfo {
    var pciVendor: UInt16 = 0
    var pciSubsystem: UInt16 = 0
    var ieeeOUI: UInt32 = 0
    var controllerID: UInt16 = 0
    var namespaces: UInt32 = 0
    var totalCapacity: UInt64 = 0

    var criticalWarning: UInt8 = 0
    var temperature: Int = 0                // Celsius
    var availableSpare: Int = 0
    var availableSpareThreshold: Int = 0
    var percentageUsed: Int = 0
    var dataUnitsRead: UInt64 = 0
    var dataUnitsWritten: UInt64 = 0
    var hostReads: UInt64 = 0
    var hostWrites: UInt64 = 0
    var controllerBusyTime: UInt64 = 0
    var powerCycles: UInt64 = 0
    var powerOnHours: UInt64 = 0
    var unsafeShutdowns: UInt64 = 0
    var mediaErrors: UInt64 = 0
    var errorLogEntries: UInt64 = 0
    var warningTempTime: UInt32 = 0
    var criticalTempTime: UInt32 = 0
    var temperatureSensors: [Int] = []      // Celsius, sensors that report
}

struct ATAAttribute {
    var id: Int
    var name: String
    var flags: UInt16
    var value: Int
    var worst: Int
    var threshold: Int
    var raw: UInt64
    var rawString: String

    var prefail: Bool { flags & 0x01 != 0 }
    var updatedOnline: Bool { flags & 0x02 != 0 }
    var failingNow: Bool { threshold > 0 && value <= threshold }
    var failedInThePast: Bool { threshold > 0 && worst <= threshold }
    var whenFailed: String { failingNow ? "FAILING_NOW" : (failedInThePast ? "In_the_past" : "-") }
}

struct ATAInfo {
    var smartEnabled = true
    /// The drive's answer to SMART RETURN STATUS; nil if the enclosure hides it.
    var driveFailing: Bool?
    var revision = 0
    var rotationRate = 0                    // 0 unknown, 1 solid state, else rpm
    var logicalSectorSize = 512
    var physicalSectorSize = 512
    var attributes: [ATAAttribute] = []

    func raw(_ id: Int) -> UInt64? { attributes.first { $0.id == id }?.raw }
    var temperature: Int? {
        guard let t = raw(194) ?? raw(190) else { return nil }
        let c = Int(t & 0xff)
        return c > 0 && c < 125 ? c : nil
    }
    var powerOnHours: UInt64? { raw(9).map { $0 & 0xffff_ffff } }
    var powerCycles: UInt64? { raw(12).map { $0 & 0xffff_ffff } }
}

struct Report {
    var device: String                      // "/dev/disk7"
    var infoName = ""                       // "/dev/disk7 [USB NVMe Realtek]"
    var deviceType = ""                     // "nvme", "ata", "sat", "sntrealtek", ...
    var model = ""
    var serial = ""
    var firmware = ""
    var capacityBytes: UInt64 = 0
    var health: Health = .unknown
    var nvme: NVMeInfo?
    var ata: ATAInfo?

    init(device: String) {
        self.device = device
        infoName = device
    }

    var isNVMe: Bool { nvme != nil }
}

struct SmartError: Error, CustomStringConvertible {
    var description: String
    init(_ message: String) { description = message }
}

// MARK: - Byte helpers

extension Array where Element == UInt8 {
    func le16(_ o: Int) -> UInt16 { UInt16(self[o]) | UInt16(self[o + 1]) << 8 }
    func le32(_ o: Int) -> UInt32 { UInt32(le16(o)) | UInt32(le16(o + 2)) << 16 }
    func le64(_ o: Int) -> UInt64 { UInt64(le32(o)) | UInt64(le32(o + 4)) << 32 }

    /// A 128-bit little-endian counter, saturated to 64 bits.
    func le128(_ o: Int) -> UInt64 { le64(o + 8) != 0 ? UInt64.max : le64(o) }

    func ascii(_ range: Range<Int>) -> String {
        let chars = self[range].map { (0x20...0x7e).contains($0) ? Character(UnicodeScalar($0)) : " " }
        return String(chars).trimmingCharacters(in: .whitespaces)
    }

    /// ATA strings are stored as big-endian 16-bit words, so each pair of bytes is swapped.
    func ataString(words: Range<Int>) -> String {
        var out = [UInt8]()
        for w in words {
            out.append(self[w * 2 + 1])
            out.append(self[w * 2])
        }
        return out.ascii(0..<out.count)
    }

    func isPrintable(_ range: Range<Int>) -> Bool {
        let slice = self[range]
        return slice.allSatisfy { (0x20...0x7e).contains($0) } && slice.contains { $0 != 0x20 }
    }
}

// MARK: - NVMe

func looksLikeNVMeIdentify(_ id: [UInt8]) -> Bool {
    id.count >= 72 && id.isPrintable(24..<64)
}

/// Fills in the report from Identify Controller data and the SMART / Health log page.
func applyNVMe(identify id: [UInt8], smartLog log: [UInt8], to report: inout Report) {
    report.serial = id.ascii(4..<24)
    report.model = id.ascii(24..<64)
    report.firmware = id.ascii(64..<72)

    var n = NVMeInfo()
    n.pciVendor = id.le16(0)
    n.pciSubsystem = id.le16(2)
    n.ieeeOUI = UInt32(id[75]) << 16 | UInt32(id[74]) << 8 | UInt32(id[73])
    n.controllerID = id.le16(78)
    if id.count >= 520 {
        n.totalCapacity = id.le128(280)
        n.namespaces = id.le32(516)
    }

    let kelvin = Int(log.le16(1))
    n.criticalWarning = log[0]
    n.temperature = kelvin > 0 ? kelvin - 273 : 0
    n.availableSpare = Int(log[3])
    n.availableSpareThreshold = Int(log[4])
    n.percentageUsed = Int(log[5])
    n.dataUnitsRead = log.le128(32)
    n.dataUnitsWritten = log.le128(48)
    n.hostReads = log.le128(64)
    n.hostWrites = log.le128(80)
    n.controllerBusyTime = log.le128(96)
    n.powerCycles = log.le128(112)
    n.powerOnHours = log.le128(128)
    n.unsafeShutdowns = log.le128(144)
    n.mediaErrors = log.le128(160)
    n.errorLogEntries = log.le128(176)
    n.warningTempTime = log.le32(192)
    n.criticalTempTime = log.le32(196)
    for i in 0..<8 {
        let k = Int(log.le16(200 + i * 2))
        n.temperatureSensors.append(k > 0 ? k - 273 : Int.min)
    }
    while n.temperatureSensors.last == Int.min { n.temperatureSensors.removeLast() }

    report.nvme = n
    report.health = n.criticalWarning == 0 ? .passed : .failed
}

// MARK: - ATA

func looksLikeATAIdentify(_ id: [UInt8]) -> Bool {
    // Word 0 bit 15 is clear for ATA devices; the model string must be readable.
    id.count >= 512 && id[1] & 0x80 == 0 && id.ataString(words: 27..<47).count > 1
        && id[54..<94].allSatisfy { (0x20...0x7e).contains($0) }
}

/// smartctl's default attribute names. smartctl also has a per-model database
/// that renames vendor-specific attributes; mac-smartctl does not.
private let ataAttributeNames: [Int: String] = [
    1: "Raw_Read_Error_Rate", 2: "Throughput_Performance", 3: "Spin_Up_Time",
    4: "Start_Stop_Count", 5: "Reallocated_Sector_Ct", 6: "Read_Channel_Margin",
    7: "Seek_Error_Rate", 8: "Seek_Time_Performance", 9: "Power_On_Hours",
    10: "Spin_Retry_Count", 11: "Calibration_Retry_Count", 12: "Power_Cycle_Count",
    13: "Read_Soft_Error_Rate", 175: "Program_Fail_Count_Chip", 176: "Erase_Fail_Count_Chip",
    177: "Wear_Leveling_Count", 178: "Used_Rsvd_Blk_Cnt_Chip", 179: "Used_Rsvd_Blk_Cnt_Tot",
    180: "Unused_Rsvd_Blk_Cnt_Tot", 181: "Program_Fail_Cnt_Total", 182: "Erase_Fail_Count_Total",
    183: "Runtime_Bad_Block", 184: "End-to-End_Error", 187: "Reported_Uncorrect",
    188: "Command_Timeout", 189: "High_Fly_Writes", 190: "Airflow_Temperature_Cel",
    191: "G-Sense_Error_Rate", 192: "Power-Off_Retract_Count", 193: "Load_Cycle_Count",
    194: "Temperature_Celsius", 195: "Hardware_ECC_Recovered", 196: "Reallocated_Event_Count",
    197: "Current_Pending_Sector", 198: "Offline_Uncorrectable", 199: "UDMA_CRC_Error_Count",
    200: "Multi_Zone_Error_Rate", 201: "Soft_Read_Error_Rate", 202: "Data_Address_Mark_Errs",
    203: "Run_Out_Cancel", 204: "Soft_ECC_Correction", 205: "Thermal_Asperity_Rate",
    206: "Flying_Height", 207: "Spin_High_Current", 208: "Spin_Buzz",
    209: "Offline_Seek_Performnce", 220: "Disk_Shift", 221: "G-Sense_Error_Rate",
    222: "Loaded_Hours", 223: "Load_Retry_Count", 224: "Load_Friction",
    225: "Load_Cycle_Count", 226: "Load-in_Time", 227: "Torq-amp_Count",
    228: "Power-off_Retract_Count", 230: "Head_Amplitude", 231: "Temperature_Celsius",
    232: "Available_Reservd_Space", 233: "Media_Wearout_Indicator", 240: "Head_Flying_Hours",
    241: "Total_LBAs_Written", 242: "Total_LBAs_Read", 250: "Read_Error_Retry_Rate",
    254: "Free_Fall_Sensor",
]

/// Fills in the report from the three 512-byte ATA structures.
/// `driveFailing` is the answer to SMART RETURN STATUS, if we got one.
func applyATA(identify id: [UInt8], data: [UInt8], thresholds: [UInt8],
              driveFailing: Bool?, to report: inout Report) {
    report.serial = id.ataString(words: 10..<20)
    report.firmware = id.ataString(words: 23..<27)
    report.model = id.ataString(words: 27..<47)

    var a = ATAInfo()
    a.driveFailing = driveFailing
    a.smartEnabled = id.le16(170) & 0x0001 != 0
    a.revision = Int(data.le16(0))
    a.rotationRate = Int(id.le16(434))

    // Word 106: sector size information, valid when bit 14 is set and bit 15 clear.
    let w106 = id.le16(212)
    if w106 & 0xc000 == 0x4000 {
        if w106 & 0x1000 != 0 { a.logicalSectorSize = Int(id.le32(234)) * 2 }
        a.physicalSectorSize = a.logicalSectorSize << Int(w106 & 0x000f)
    }

    let lba48 = id.le64(200)
    let lba28 = UInt64(id.le32(120))
    let sectors = (id.le16(166) & 0x0400 != 0 && lba48 != 0) ? lba48 : lba28
    if sectors > 0 { report.capacityBytes = sectors * UInt64(a.logicalSectorSize) }

    var limits = [Int: Int]()
    for i in 0..<30 {
        let o = 2 + i * 12
        if thresholds[o] != 0 { limits[Int(thresholds[o])] = Int(thresholds[o + 1]) }
    }
    for i in 0..<30 {
        let o = 2 + i * 12
        let id = Int(data[o])
        if id == 0 { continue }
        var raw: UInt64 = 0
        for b in (0..<6).reversed() { raw = raw << 8 | UInt64(data[o + 5 + b]) }
        // Temperatures keep the reading in the low byte and limits above it.
        var text = String(raw)
        if id == 190 || id == 194, raw > 0xff {
            let low = Int((raw >> 16) & 0xff), high = Int((raw >> 32) & 0xff)
            text = low > 0 || high > 0 ? "\(raw & 0xff) (Min/Max \(low)/\(high))" : String(raw & 0xffff)
        }
        a.attributes.append(ATAAttribute(
            id: id, name: ataAttributeNames[id] ?? "Unknown_Attribute", flags: data.le16(o + 1),
            value: Int(data[o + 3]), worst: Int(data[o + 4]), threshold: limits[id] ?? 0,
            raw: raw, rawString: text))
    }
    report.ata = a

    if let driveFailing {
        report.health = driveFailing ? .failed : .passed
    } else if a.attributes.isEmpty {
        report.health = .unknown
    } else {
        // The enclosure hides the drive's verdict; apply the drive's own rule.
        report.health = a.attributes.contains { $0.prefail && $0.failingNow } ? .failed : .passed
    }
}
