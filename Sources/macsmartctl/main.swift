// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import Foundation

let version = "1.0.0"

let usage = """
Usage: mac-smartctl [options] device

============================================ SHOW INFORMATION OPTIONS =====

  -h, --help, --usage
         Display this help and exit

  -V, --version
         Print version and exit

  -i, --info
         Show identity information for device

  --scan
         Scan for devices

  -a, --all
         Show all SMART information for device (the default)

  -x, --xall
         Same as -a; mac-smartctl reads no extended logs

=================================================== RUN-TIME BEHAVIOR =====

  -j, --json
         Print output in JSON format, with smartctl's key names

  -d TYPE, --device=TYPE
         Specify device type to one of:
         auto, nvme, ata, sat, sntrealtek, sntasmedia, sntjmicron

  --force
         Unmount a USB drive even if files on it are open

  --debug
         Show the SCSI commands sent to a USB drive (as smartctl -r ioctl)

============================================== SMART READ AND DISPLAY =====

  -H, --health
         Show device SMART health status

  -A, --attributes
         Display device SMART vendor-specific Attributes and values

=============================================== MAC-SMARTCTL EXAMPLES =====

  mac-smartctl --scan                 (Lists the drives and how they are reached)
  mac-smartctl -a /dev/disk0          (Prints all SMART information)
  mac-smartctl -H disk7               (Prints the health status only)
  mac-smartctl -a -d sntrealtek disk7 (Forces the Realtek USB NVMe protocol)

USB drives: macOS cannot pass SMART commands to a USB drive, so mac-smartctl
unmounts the drive, takes it from macOS for a few seconds, talks to the
enclosure directly and hands it back. This needs root; mac-smartctl asks sudo.
"""

func say(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

// MARK: - Arguments

let argv = CommandLine.arguments
var args = Array(argv.dropFirst())
var sections = Sections()
var json = false, force = false, debug = false, scan = false
var deviceType = "auto"
var names = [String]()

func badUsage(_ message: String) -> Never {
    print(banner())
    print(message + "\n\nUse mac-smartctl -h to get a usage summary\n")
    exit(ExitStatus.commandLine)
}

func setDeviceType(_ type: String) {
    let known = ["auto", "nvme", "ata"] + Bridge.allCases.map(\.rawValue)
    guard known.contains(type) else {
        badUsage("=======> INVALID ARGUMENT TO -d: \(type)\n=======> VALID ARGUMENTS ARE: \(known.joined(separator: ", ")) <=======")
    }
    deviceType = type
}

while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "-h", "--help", "--usage":
        print(banner())
        print(usage)
        exit(0)
    case "-V", "--version", "--copyright", "--license":
        print(banner())
        print("""
            Copyright (C) 2026 James Carruthers
            mac-smartctl comes with ABSOLUTELY NO WARRANTY. This is free software, and
            you are welcome to redistribute it under the terms of the GNU General
            Public License; either version 2, or (at your option) any later version.
            See https://www.gnu.org/licenses/ for details.

            """)
        exit(0)
    case "-i", "--info": sections.info = true
    case "-H", "--health": sections.health = true
    case "-A", "--attributes": sections.attributes = true
    case "-a", "--all", "-x", "--xall": sections = Sections(info: true, health: true, attributes: true)
    case "-j", "--json": json = true
    case "--scan", "--scan-open": scan = true
    case "--force": force = true
    case "--debug": debug = true
    case "-d", "--device":
        guard !args.isEmpty else { badUsage("=======> ARGUMENT REQUIRED FOR OPTION: d <=======") }
        setDeviceType(args.removeFirst())
    default:
        if arg.hasPrefix("--json=") {
            json = true
        } else if arg.hasPrefix("--device=") {
            setDeviceType(String(arg.dropFirst("--device=".count)))
        } else if arg.hasPrefix("-d"), !arg.hasPrefix("--"), arg.count > 2 {
            setDeviceType(String(arg.dropFirst(2)))
        } else if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.count > 2,
                  arg.dropFirst().allSatisfy({ "iHAaxj".contains($0) }) {
            // Grouped short options, e.g. -iH
            args.insert(contentsOf: arg.dropFirst().map { "-\($0)" }, at: 0)
        } else if arg.hasPrefix("-") {
            badUsage("=======> INVALID OPTION: \(arg.drop { $0 == "-" }) <=======")
        } else {
            names.append(arg)
        }
    }
}
if !sections.info && !sections.health && !sections.attributes {
    sections = Sections(info: true, health: true, attributes: true)
}

let disks = listDisks()

// MARK: - --scan

if scan {
    var devices = [[String: Any]]()
    for d in disks {
        let name = "/dev/" + d.bsdName
        switch d.access {
        case .nativeNVMe:
            if !json { print("\(name) -d nvme # \(name), NVMe device") }
            devices.append(["name": name, "info_name": name, "type": "nvme", "protocol": "NVMe"])
        case .nativeATA:
            if !json { print("\(name) -d ata # \(name), ATA device") }
            devices.append(["name": name, "info_name": name, "type": "ata", "protocol": "ATA"])
        case .usb:
            let type = Bridge.candidates(vendorID: d.usbVendorID)[0].rawValue
            let id = String(format: "0x%04x:0x%04x", d.usbVendorID, d.usbProductID)
            let info = "\(name) [USB \(id) \(d.usbName)]"
            if !json { print("\(name) -d \(type) # \(info), needs root, unmounted while read") }
            devices.append(["name": name, "info_name": info, "type": type, "protocol": "USB"])
        case .unsupported:
            break
        }
    }
    if json {
        var out = jsonEnvelope(argv: argv, exitStatus: 0, messages: [])
        out["devices"] = devices
        printJSON(out)
    }
    exit(0)
}

// MARK: - Read one device

/// Ends the run with an error, in text or JSON as asked.
func fail(_ message: String, status: Int32, device: String? = nil) -> Never {
    if json {
        var out = jsonEnvelope(argv: argv, exitStatus: status, messages: [message])
        if let device { out["device"] = ["name": device, "info_name": device] }
        printJSON(out)
    } else {
        print(message + "\n")
    }
    exit(status)
}

guard names.count == 1 else {
    if names.isEmpty {
        badUsage("ERROR: mac-smartctl requires a device name as the final command-line argument.")
    }
    badUsage("ERROR: mac-smartctl takes ONE device name as the final command-line argument.\nYou have provided \(names.count) device names:\n" + names.joined(separator: "\n"))
}
let device = names[0]
if !json { print(banner()) }

guard let bsd = normalizeDiskName(device), var disk = disks.first(where: { $0.bsdName == bsd }) else {
    fail("mac-smartctl open device: \(device) failed: No such physical drive (see mac-smartctl --scan)",
         status: ExitStatus.openFailed, device: device)
}
let path = "/dev/" + disk.bsdName

// -d overrides what was detected.
var forcedBridge: Bridge?
switch deviceType {
case "auto":
    break
case "nvme", "ata":
    let wanted: Disk.Access = deviceType == "nvme" ? .nativeNVMe : .nativeATA
    guard disk.access == wanted else {
        fail("mac-smartctl open device: \(path) [\(deviceType)] failed: macOS offers no \(deviceType.uppercased()) SMART interface for this drive",
             status: ExitStatus.openFailed, device: path)
    }
default:
    guard disk.usbDeviceID != 0 else {
        fail("mac-smartctl open device: \(path) [\(deviceType)] failed: Not a USB drive",
             status: ExitStatus.openFailed, device: path)
    }
    disk.access = .usb
    forcedBridge = Bridge(rawValue: deviceType)
}
if disk.access == .unsupported {
    fail("mac-smartctl open device: \(path) failed: Operation not supported by device",
         status: ExitStatus.openFailed, device: path)
}

// USB drives need root to be taken away from the macOS storage driver.
if disk.access == .usb, geteuid() != 0 {
    guard isatty(STDIN_FILENO) != 0 else {
        fail("mac-smartctl open device: \(path) failed: Permission denied (USB drives need root: run with sudo)",
             status: ExitStatus.openFailed, device: path)
    }
    say("USB drives need root; asking sudo.")
    let executable = Bundle.main.executablePath ?? argv[0]
    var cargs: [UnsafeMutablePointer<CChar>?] = (["sudo", executable] + argv.dropFirst()).map { strdup($0) }
    cargs.append(nil)
    execvp("sudo", cargs)
    fail("mac-smartctl open device: \(path) failed: could not run sudo", status: ExitStatus.openFailed, device: path)
}

@discardableResult
func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = arguments
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
}

struct OpenError: Error {
    var message: String
}

func readUSB(_ disk: Disk) throws -> Report {
    let unmount = run("/usr/sbin/diskutil", ["unmountDisk"] + (force ? ["force"] : []) + ["/dev/" + disk.bsdName])
    guard unmount.status == 0 else {
        throw OpenError(message: "Device busy: its volumes could not be unmounted, so it was left alone "
            + "(close what is using it, or add --force)\n\(unmount.output)")
    }
    let usb: USBMassStorage
    do {
        usb = try USBMassStorage(vendorID: disk.usbVendorID, productID: disk.usbProductID,
                                 locationID: disk.usbLocationID, verbose: debug)
    } catch {
        run("/usr/sbin/diskutil", ["mountDisk", "/dev/" + disk.bsdName])
        throw OpenError(message: (error as? SmartError)?.description ?? error.localizedDescription)
    }
    defer { usb.close() }       // hands the drive back; macOS mounts it again
    return try readThroughBridge(usb, disk: disk, forced: forcedBridge) { if debug { say("  " + $0) } }
}

let report: Report
do {
    report = disk.access == .usb ? try readUSB(disk) : try readNative(disk)
} catch let error as OpenError {
    fail("mac-smartctl open device: \(path) failed: \(error.message)", status: ExitStatus.openFailed, device: path)
} catch {
    let message = (error as? SmartError)?.description ?? error.localizedDescription
    fail("Read SMART Data failed: \(message)", status: ExitStatus.commandFailed, device: path)
}

let status = exitStatus(for: report)
if json {
    var out = jsonEnvelope(argv: argv, exitStatus: status, messages: [])
    out.merge(jsonReport(report, sections: sections)) { _, new in new }
    printJSON(out)
} else {
    printReport(report, sections: sections)
}
exit(status)
