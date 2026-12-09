// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import Foundation
import IOKit
import CSmartKit

/// One physical disk as macOS sees it.
struct Disk {
    enum Access {
        case nativeNVMe     // Apple's NVMe SMART plug-in
        case nativeATA      // Apple's ATA SMART plug-in
        case usb            // macOS offers nothing; we talk to the USB bridge ourselves
        case unsupported
    }

    var bsdName: String
    var mediaName: String
    var sizeBytes: UInt64
    var interconnect: String     // "USB", "Apple Fabric", "PCI-Express", "SATA", ...
    var location: String         // "Internal" / "External"
    var access: Access
    /// Registry entry IDs, so that the services can be found again later.
    var smartServiceID: UInt64 = 0
    var usbDeviceID: UInt64 = 0
    var usbVendorID: Int = 0
    var usbProductID: Int = 0
    var usbLocationID: UInt32 = 0
    var usbName: String = ""

    var connection: String {
        let place = location.isEmpty ? "" : location.lowercased() + " "
        return place + (interconnect.isEmpty ? "unknown" : interconnect)
    }
}

func registryProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
}

func registryID(_ entry: io_registry_entry_t) -> UInt64 {
    var id: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(entry, &id)
    return id
}

/// Returns a retained service for a registry entry ID, or 0.
func service(withRegistryID id: UInt64) -> io_service_t {
    IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
}

func normalizeDiskName(_ arg: String) -> String? {
    var name = arg
    for prefix in ["/dev/rdisk", "/dev/disk"] where name.hasPrefix(prefix) {
        name = "disk" + name.dropFirst(prefix.count)
    }
    guard name.hasPrefix("disk") else { return nil }
    // Reduce a partition (disk8s2) to its whole disk (disk8).
    let digits = name.dropFirst(4).prefix { $0.isNumber }
    return digits.isEmpty ? nil : "disk" + digits
}

/// Lists the physical whole disks (no disk images, no synthesized APFS containers).
func listDisks() -> [Disk] {
    var disks = [Disk]()
    let match = IOServiceMatching("IOMedia") as NSMutableDictionary
    match["Whole"] = true
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else {
        return []
    }
    defer { IOObjectRelease(iterator) }

    while case let media = IOIteratorNext(iterator), media != 0 {
        defer { IOObjectRelease(media) }
        guard let bsd = registryProperty(media, "BSD Name") as? String else { continue }

        var disk = Disk(bsdName: bsd,
                        mediaName: (registryProperty(media, "IORegistryEntryName") as? String) ?? "",
                        sizeBytes: (registryProperty(media, "Size") as? NSNumber)?.uint64Value ?? 0,
                        interconnect: "", location: "", access: .unsupported)
        var nameBuffer = [CChar](repeating: 0, count: 128)
        if IORegistryEntryGetName(media, &nameBuffer) == KERN_SUCCESS {
            disk.mediaName = String(cString: nameBuffer)
        }

        // Walk up the registry looking for the SMART-capable driver, the
        // protocol description and (for USB drives) the USB device.
        var synthesized = false
        var nvmeID: UInt64 = 0, ataID: UInt64 = 0
        var entry = media
        IOObjectRetain(entry)
        while true {
            var parent: io_registry_entry_t = 0
            let ok = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS
            IOObjectRelease(entry)
            guard ok, parent != 0 else { break }
            entry = parent

            if IOObjectConformsTo(entry, "IOMedia") != 0 { synthesized = true }
            if nvmeID == 0, registryProperty(entry, "NVMe SMART Capable") != nil {
                nvmeID = registryID(entry)
            }
            if ataID == 0, registryProperty(entry, "SMART Capable") != nil {
                ataID = registryID(entry)
            }
            if disk.interconnect.isEmpty,
               let proto = registryProperty(entry, "Protocol Characteristics") as? [String: Any] {
                disk.interconnect = (proto["Physical Interconnect"] as? String) ?? ""
                disk.location = (proto["Physical Interconnect Location"] as? String) ?? ""
            }
            if disk.usbDeviceID == 0, IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 {
                disk.usbDeviceID = registryID(entry)
                disk.usbVendorID = (registryProperty(entry, "idVendor") as? NSNumber)?.intValue ?? 0
                disk.usbProductID = (registryProperty(entry, "idProduct") as? NSNumber)?.intValue ?? 0
                disk.usbLocationID = (registryProperty(entry, "locationID") as? NSNumber)?.uint32Value ?? 0
                let vendor = (registryProperty(entry, "USB Vendor Name") as? String) ?? ""
                let product = (registryProperty(entry, "USB Product Name") as? String) ?? ""
                disk.usbName = [vendor, product].filter { !$0.isEmpty }.joined(separator: " ")
            }
        }
        if synthesized || disk.interconnect == "Virtual Interface" { continue }

        if nvmeID != 0 {
            disk.access = .nativeNVMe
            disk.smartServiceID = nvmeID
        } else if ataID != 0 {
            disk.access = .nativeATA
            disk.smartServiceID = ataID
        } else if disk.usbDeviceID != 0 {
            disk.access = .usb
            if disk.interconnect.isEmpty { disk.interconnect = "USB" }
        }
        disks.append(disk)
    }
    return disks.sorted {
        (Int($0.bsdName.dropFirst(4)) ?? 0) < (Int($1.bsdName.dropFirst(4)) ?? 0)
    }
}

/// Reads SMART data through Apple's own plug-ins. Works without root.
func readNative(_ disk: Disk) throws -> Report {
    var report = Report(device: "/dev/" + disk.bsdName)
    report.capacityBytes = disk.sizeBytes
    report.deviceType = disk.access == .nativeNVMe ? "nvme" : "ata"

    let svc = service(withRegistryID: disk.smartServiceID)
    guard svc != 0 else { throw SmartError("No such device") }
    defer { IOObjectRelease(svc) }

    if disk.access == .nativeNVMe {
        var identify = [UInt8](repeating: 0, count: 4096)
        var log = [UInt8](repeating: 0, count: 512)
        let err = msk_nvme_read(svc, &identify, &log)
        guard err == 0 else {
            throw SmartError("NVMe SMART request failed: IOReturn 0x\(String(UInt32(bitPattern: err), radix: 16))")
        }
        applyNVMe(identify: identify, smartLog: log, to: &report)
    } else {
        var identify = [UInt8](repeating: 0, count: 512)
        var data = [UInt8](repeating: 0, count: 512)
        var thresholds = [UInt8](repeating: 0, count: 512)
        var failing: Int32 = -1
        let err = msk_ata_read(svc, &identify, &data, &thresholds, &failing)
        guard err == 0 else {
            throw SmartError("ATA SMART request failed: IOReturn 0x\(String(UInt32(bitPattern: err), radix: 16))")
        }
        applyATA(identify: identify, data: data, thresholds: thresholds,
                 driveFailing: failing < 0 ? nil : failing == 1, to: &report)
    }
    return report
}
