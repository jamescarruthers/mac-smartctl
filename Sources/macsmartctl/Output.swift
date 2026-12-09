// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import Foundation

// Output follows smartctl (smartmontools) so that people and scripts used to
// it find what they expect: the same sections, labels and JSON keys.

struct Sections {
    var info = false
    var health = false
    var attributes = false
}

func platformInfo() -> String {
    var u = utsname()
    uname(&u)
    func field<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
    return "Darwin \(field(u.release)) \(field(u.machine))"
}

func banner() -> String {
    "mac-smartctl \(version) [\(platformInfo())]\nSMART data reader for macOS, in the style of smartctl\n"
}

func withCommas(_ n: UInt64) -> String {
    var out = ""
    for (i, c) in String(n).reversed().enumerated() {
        if i > 0 && i % 3 == 0 { out.append(",") }
        out.append(c)
    }
    return String(out.reversed())
}

/// Capacity to three significant figures, as smartctl prints it: "256 GB", "1.00 TB".
func capacityString(_ bytes: UInt64) -> String {
    let units = ["bytes", "KB", "MB", "GB", "TB", "PB", "EB"]
    var value = Double(bytes)
    var unit = 0
    while value >= 1000, unit < units.count - 1 {
        value /= 1000
        unit += 1
    }
    if unit == 0 { return "\(bytes) bytes" }
    // Truncated, not rounded, as smartctl does.
    let scale = value >= 100 ? 1.0 : (value >= 10 ? 10.0 : 100.0)
    value = (value * scale).rounded(.down) / scale
    return String(format: scale == 1 ? "%.0f %@" : (scale == 10 ? "%.1f %@" : "%.2f %@"), value, units[unit])
}

private func localTime() -> String {
    var now = time(nil)
    var parts = tm()
    localtime_r(&now, &parts)
    var buffer = [CChar](repeating: 0, count: 64)
    strftime(&buffer, buffer.count, "%a %b %e %H:%M:%S %Y %Z", &parts)
    return String(cString: buffer)
}

private let nvmeWarnings: [(UInt8, String)] = [
    (0x01, "available spare has fallen below threshold"),
    (0x02, "temperature is above or below threshold"),
    (0x04, "NVM subsystem reliability has been degraded"),
    (0x08, "media has been placed in read only mode"),
    (0x10, "volatile memory backup device has failed"),
]

// MARK: - Text

func printReport(_ r: Report, sections: Sections) {
    if let n = r.nvme {
        func row(_ label: String, _ value: String) {
            print((label + ":").padding(toLength: 36, withPad: " ", startingAt: 0) + value)
        }
        if sections.info {
            print("=== START OF INFORMATION SECTION ===")
            row("Model Number", r.model)
            row("Serial Number", r.serial)
            row("Firmware Version", r.firmware)
            if n.pciVendor == n.pciSubsystem {
                row("PCI Vendor/Subsystem ID", String(format: "0x%04x", n.pciVendor))
            } else {
                row("PCI Vendor ID", String(format: "0x%04x", n.pciVendor))
                row("PCI Vendor Subsystem ID", String(format: "0x%04x", n.pciSubsystem))
            }
            row("IEEE OUI Identifier", String(format: "0x%06x", n.ieeeOUI))
            if n.totalCapacity > 0 {
                row("Total NVM Capacity", "\(withCommas(n.totalCapacity)) [\(capacityString(n.totalCapacity))]")
            }
            row("Controller ID", String(n.controllerID))
            if n.namespaces > 0 { row("Number of Namespaces", String(n.namespaces)) }
            if r.capacityBytes > 0 {
                row("Namespace 1 Size/Capacity", "\(withCommas(r.capacityBytes)) [\(capacityString(r.capacityBytes))]")
            }
            row("Local Time is", localTime())
            print("")
        }
        if sections.health || sections.attributes {
            print("=== START OF SMART DATA SECTION ===")
        }
        if sections.health {
            if r.health == .passed {
                print("SMART overall-health self-assessment test result: PASSED")
            } else {
                print("SMART overall-health self-assessment test result: FAILED!")
                for (bit, text) in nvmeWarnings where n.criticalWarning & bit != 0 { print("- " + text) }
            }
            print("")
        }
        if sections.attributes {
            print("SMART/Health Information (NVMe Log 0x02, NSID 0xffffffff)")
            row("Critical Warning", String(format: "0x%02x", n.criticalWarning))
            row("Temperature", "\(n.temperature) Celsius")
            row("Available Spare", "\(n.availableSpare)%")
            row("Available Spare Threshold", "\(n.availableSpareThreshold)%")
            row("Percentage Used", "\(n.percentageUsed)%")
            func units(_ u: UInt64) -> String {
                let (bytes, overflow) = u.multipliedReportingOverflow(by: 512_000)
                return overflow ? withCommas(u) : "\(withCommas(u)) [\(capacityString(bytes))]"
            }
            row("Data Units Read", units(n.dataUnitsRead))
            row("Data Units Written", units(n.dataUnitsWritten))
            row("Host Read Commands", withCommas(n.hostReads))
            row("Host Write Commands", withCommas(n.hostWrites))
            row("Controller Busy Time", withCommas(n.controllerBusyTime))
            row("Power Cycles", withCommas(n.powerCycles))
            row("Power On Hours", withCommas(n.powerOnHours))
            row("Unsafe Shutdowns", withCommas(n.unsafeShutdowns))
            row("Media and Data Integrity Errors", withCommas(n.mediaErrors))
            row("Error Information Log Entries", withCommas(n.errorLogEntries))
            if n.warningTempTime > 0 || n.criticalTempTime > 0 {
                row("Warning  Comp. Temperature Time", String(n.warningTempTime))
                row("Critical Comp. Temperature Time", String(n.criticalTempTime))
            }
            for (i, t) in n.temperatureSensors.enumerated() where t != Int.min {
                row("Temperature Sensor \(i + 1)", "\(t) Celsius")
            }
            print("")
        }
    }

    if let a = r.ata {
        func row(_ label: String, _ value: String) {
            print((label + ":").padding(toLength: 18, withPad: " ", startingAt: 0) + value)
        }
        if sections.info {
            print("=== START OF INFORMATION SECTION ===")
            row("Device Model", r.model)
            row("Serial Number", r.serial)
            row("Firmware Version", r.firmware)
            row("User Capacity", "\(withCommas(r.capacityBytes)) bytes [\(capacityString(r.capacityBytes))]")
            if a.logicalSectorSize == a.physicalSectorSize {
                row("Sector Size", "\(a.logicalSectorSize) bytes logical/physical")
            } else {
                row("Sector Sizes", "\(a.logicalSectorSize) bytes logical, \(a.physicalSectorSize) bytes physical")
            }
            if a.rotationRate == 1 {
                row("Rotation Rate", "Solid State Device")
            } else if a.rotationRate > 1 {
                row("Rotation Rate", "\(a.rotationRate) rpm")
            }
            row("Local Time is", localTime())
            print("SMART support is: Available - device has SMART capability.")
            print("SMART support is: \(a.smartEnabled ? "Enabled" : "Disabled")")
            print("")
        }
        if sections.health || sections.attributes {
            print("=== START OF READ SMART DATA SECTION ===")
        }
        if sections.health {
            switch r.health {
            case .passed:
                print("SMART overall-health self-assessment test result: PASSED")
            case .failed:
                print("SMART overall-health self-assessment test result: FAILED!")
                print("Drive failure expected in less than 24 hours. SAVE ALL DATA.")
            case .unknown:
                print("SMART overall-health self-assessment test result: UNKNOWN!")
            }
            if a.driveFailing == nil {
                print("SMART Status command failed through this USB bridge; result taken from the Attributes.")
            }
            let marginal = a.attributes.filter { $0.failingNow || $0.failedInThePast }
            if !marginal.isEmpty, !sections.attributes {
                print(r.health == .failed ? "Failed Attributes:" : "Please note the following marginal Attributes:")
                printAttributeTable(marginal)
            }
            print("")
        }
        if sections.attributes {
            print("SMART Attributes Data Structure revision number: \(a.revision)")
            print("Vendor Specific SMART Attributes with Thresholds:")
            printAttributeTable(a.attributes)
            print("")
        }
    }
}

private func printAttributeTable(_ attributes: [ATAAttribute]) {
    print("ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE")
    for x in attributes {
        let name = x.name.padding(toLength: max(23, x.name.count), withPad: " ", startingAt: 0)
        print(String(format: "%3d %@ 0x%04x   %03d   %03d   %03d    %@ %@ %@ %@", x.id, name, x.flags,
                     x.value, x.worst, x.threshold,
                     (x.prefail ? "Pre-fail" : "Old_age").padding(toLength: 9, withPad: " ", startingAt: 0),
                     (x.updatedOnline ? "Always" : "Offline").padding(toLength: 8, withPad: " ", startingAt: 0),
                     x.whenFailed.padding(toLength: 11, withPad: " ", startingAt: 0), x.rawString))
    }
}

// MARK: - Exit status

/// smartctl's exit status bits that apply to what mac-smartctl reads.
struct ExitStatus {
    static let commandLine: Int32 = 1 << 0      // bad command line
    static let openFailed: Int32 = 1 << 1       // device could not be opened
    static let commandFailed: Int32 = 1 << 2    // a SMART command failed
    static let diskFailing: Int32 = 1 << 3      // SMART status: DISK FAILING
    static let prefailNow: Int32 = 1 << 4       // a pre-fail attribute is at its threshold
    static let failedBefore: Int32 = 1 << 5     // an attribute is or was at its threshold
}

func exitStatus(for r: Report) -> Int32 {
    var status: Int32 = 0
    if r.health == .failed { status |= ExitStatus.diskFailing }
    if let a = r.ata {
        if a.attributes.contains(where: { $0.prefail && $0.failingNow }) { status |= ExitStatus.prefailNow }
        if a.attributes.contains(where: {
            ($0.failingNow && !$0.prefail) || ($0.failedInThePast && !$0.failingNow)
        }) { status |= ExitStatus.failedBefore }
    }
    return status
}

// MARK: - JSON

/// The same top-level keys as `smartctl --json`, for the data mac-smartctl reads.
func jsonEnvelope(argv: [String], exitStatus: Int32, messages: [String]) -> [String: Any] {
    var tool: [String: Any] = [
        "version": version.split(separator: ".").compactMap { Int($0) },
        "platform_info": platformInfo(),
        "build_info": "(mac-smartctl)",
        "argv": argv,
        "exit_status": Int(exitStatus),
    ]
    if !messages.isEmpty {
        tool["messages"] = messages.map { ["string": $0, "severity": "error"] }
    }
    let now = Int(time(nil))
    return [
        "json_format_version": [1, 0],
        "smartctl": tool,
        "local_time": ["time_t": now, "asctime": localTime()],
    ]
}

func jsonReport(_ r: Report, sections: Sections) -> [String: Any] {
    var j: [String: Any] = [
        "device": [
            "name": r.device, "info_name": r.infoName, "type": r.deviceType,
            "protocol": r.isNVMe ? "NVMe" : "ATA",
        ]
    ]
    if sections.info {
        j["model_name"] = r.model
        j["serial_number"] = r.serial
        j["firmware_version"] = r.firmware
        j["user_capacity"] = ["bytes": r.capacityBytes]
        j["smart_support"] = ["available": true, "enabled": r.ata?.smartEnabled ?? true]
    }
    if sections.health, r.health != .unknown {
        var status: [String: Any] = ["passed": r.health == .passed]
        if let n = r.nvme { status["nvme"] = ["value": Int(n.criticalWarning)] }
        j["smart_status"] = status
    }

    if let n = r.nvme {
        if sections.info {
            j["nvme_pci_vendor"] = ["id": Int(n.pciVendor), "subsystem_id": Int(n.pciSubsystem)]
            j["nvme_ieee_oui_identifier"] = Int(n.ieeeOUI)
            j["nvme_controller_id"] = Int(n.controllerID)
            j["nvme_number_of_namespaces"] = Int(n.namespaces)
            if n.totalCapacity > 0 { j["nvme_total_capacity"] = n.totalCapacity }
        }
        if sections.attributes {
            var log: [String: Any] = [
                "critical_warning": Int(n.criticalWarning),
                "temperature": n.temperature,
                "available_spare": n.availableSpare,
                "available_spare_threshold": n.availableSpareThreshold,
                "percentage_used": n.percentageUsed,
                "data_units_read": n.dataUnitsRead,
                "data_units_written": n.dataUnitsWritten,
                "host_reads": n.hostReads,
                "host_writes": n.hostWrites,
                "controller_busy_time": n.controllerBusyTime,
                "power_cycles": n.powerCycles,
                "power_on_hours": n.powerOnHours,
                "unsafe_shutdowns": n.unsafeShutdowns,
                "media_errors": n.mediaErrors,
                "num_err_log_entries": n.errorLogEntries,
                "warning_temp_time": Int(n.warningTempTime),
                "critical_comp_time": Int(n.criticalTempTime),
            ]
            let sensors = n.temperatureSensors.filter { $0 != Int.min }
            if !sensors.isEmpty { log["temperature_sensors"] = sensors }
            j["nvme_smart_health_information_log"] = log
            j["temperature"] = ["current": n.temperature]
            j["power_cycle_count"] = n.powerCycles
            j["power_on_time"] = ["hours": n.powerOnHours]
        }
    }

    if let a = r.ata {
        if sections.info {
            j["logical_block_size"] = a.logicalSectorSize
            j["physical_block_size"] = a.physicalSectorSize
            if a.rotationRate > 0 { j["rotation_rate"] = a.rotationRate == 1 ? 0 : a.rotationRate }
        }
        if sections.attributes {
            let table: [[String: Any]] = a.attributes.map { x in
                let f = x.flags
                let letters = [(0x01, "P"), (0x02, "O"), (0x04, "S"), (0x08, "R"), (0x10, "C"), (0x20, "K")]
                    .map { f & UInt16($0.0) != 0 ? $0.1 : "-" }.joined()
                return [
                    "id": x.id, "name": x.name, "value": x.value, "worst": x.worst,
                    "thresh": x.threshold,
                    "when_failed": x.failingNow ? "now" : (x.failedInThePast ? "past" : ""),
                    "flags": [
                        "value": Int(f), "string": letters + " ",
                        "prefailure": f & 0x01 != 0, "updated_online": f & 0x02 != 0,
                        "performance": f & 0x04 != 0, "error_rate": f & 0x08 != 0,
                        "event_count": f & 0x10 != 0, "auto_keep": f & 0x20 != 0,
                    ],
                    "raw": ["value": x.raw, "string": x.rawString],
                ]
            }
            j["ata_smart_attributes"] = ["revision": a.revision, "table": table]
            if let t = a.temperature { j["temperature"] = ["current": t] }
            if let c = a.powerCycles { j["power_cycle_count"] = c }
            if let h = a.powerOnHours { j["power_on_time"] = ["hours": h] }
        }
    }
    return j
}

func printJSON(_ object: [String: Any]) {
    let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let data = try? JSONSerialization.data(withJSONObject: object, options: options),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}
