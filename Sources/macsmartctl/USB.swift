// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

import Foundation
import IOKit
import CSmartKit

/// Result of one SCSI command.
struct SCSIResult {
    var data: [UInt8] = []
    /// 0 = good, 1 = check condition (see `sense`).
    var status: UInt8 = 0
    var sense: [UInt8] = []
    var ok: Bool { status == 0 }
}

protocol SCSITransport {
    func execute(cdb: [UInt8], dataIn: Int, dataOut: [UInt8]?, wantSense: Bool) throws -> SCSIResult
}

extension SCSITransport {
    func read(_ cdb: [UInt8], length: Int) throws -> SCSIResult {
        try execute(cdb: cdb, dataIn: length, dataOut: nil, wantSense: true)
    }
    func write(_ cdb: [UInt8], data: [UInt8]) throws -> SCSIResult {
        try execute(cdb: cdb, dataIn: 0, dataOut: data, wantSense: true)
    }
}

/// Talks SCSI to a USB mass-storage device directly, using the Bulk-Only
/// Transport, after taking the device away from the macOS storage driver.
///
/// macOS has no SCSI pass-through for disks, so this is the only way to send
/// SMART commands to a USB drive without installing a kernel extension. While
/// the device is captured it is not a disk as far as macOS is concerned, so it
/// must be unmounted first. Closing hands it back and macOS mounts it again.
final class USBMassStorage: SCSITransport {
    private var usb: OpaquePointer?
    private var tag: UInt32 = 0x4d53_0000
    private let timeout: UInt32 = 10_000
    var verbose: Bool

    init(vendorID: Int, productID: Int, locationID: UInt32, verbose: Bool = false) throws {
        self.verbose = verbose
        var message = [CChar](repeating: 0, count: 256)
        usb = msk_usb_open(UInt16(vendorID), UInt16(productID), locationID, &message, message.count)
        guard usb != nil else { throw SmartError(String(cString: message)) }
    }

    /// Hands the device back to macOS, which mounts it again.
    func close() {
        msk_usb_close(usb)
        usb = nil
    }

    private func log(_ text: @autoclosure () -> String) {
        if verbose { FileHandle.standardError.write(Data(("  usb: " + text() + "\n").utf8)) }
    }

    private func name(_ code: Int32) -> String { String(cString: msk_usb_error_name(code)) }

    func execute(cdb: [UInt8], dataIn: Int, dataOut: [UInt8]?, wantSense: Bool) throws -> SCSIResult {
        var result = try transact(cdb: cdb, dataIn: dataIn, dataOut: dataOut)
        if result.status == 1, wantSense {
            // REQUEST SENSE, asking for descriptor-format sense data.
            let sense = try transact(cdb: [0x03, 0x01, 0, 0, 252, 0], dataIn: 252, dataOut: nil)
            result.sense = sense.data
            log("sense: " + sense.data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " "))
        }
        return result
    }

    private func transact(cdb: [UInt8], dataIn: Int, dataOut: [UInt8]?) throws -> SCSIResult {
        guard let usb else { throw SmartError("USB device is not open") }
        tag &+= 1
        let length = dataOut?.count ?? dataIn
        log("cdb " + cdb.map { String(format: "%02x", $0) }.joined(separator: " ") + "  (\(dataOut != nil ? "out" : "in") \(length))")

        // Command Block Wrapper
        var cbw = [UInt8](repeating: 0, count: 31)
        cbw[0...3] = [0x55, 0x53, 0x42, 0x43]   // "USBC"
        for i in 0..<4 {
            cbw[4 + i] = UInt8(truncatingIfNeeded: tag >> (8 * UInt32(i)))
            cbw[8 + i] = UInt8(truncatingIfNeeded: UInt32(length) >> (8 * UInt32(i)))
        }
        cbw[12] = dataOut == nil ? 0x80 : 0x00
        cbw[14] = UInt8(cdb.count)
        cbw.replaceSubrange(15..<(15 + cdb.count), with: cdb)

        var moved: Int32 = 0
        var rc = msk_usb_bulk(usb, 0, &cbw, 31, &moved, timeout)
        guard rc == 0, moved == 31 else {
            msk_usb_reset_recovery(usb)
            throw SmartError("USB command failed to send: \(name(rc))")
        }

        // Data phase. A stall here is how a bridge says "no"; the status follows.
        var result = SCSIResult()
        if var out = dataOut, !out.isEmpty {
            rc = msk_usb_bulk(usb, 0, &out, Int32(out.count), &moved, timeout)
            if rc != 0 {
                log("data-out phase: \(name(rc))")
                msk_usb_clear_stall(usb, 0)
            }
        } else if dataIn > 0 {
            var buffer = [UInt8](repeating: 0, count: dataIn)
            rc = msk_usb_bulk(usb, 1, &buffer, Int32(dataIn), &moved, timeout)
            if rc == 0 {
                result.data = Array(buffer.prefix(Int(moved)))
            } else {
                log("data-in phase: \(name(rc))")
                msk_usb_clear_stall(usb, 1)
            }
        }

        // Command Status Wrapper (one retry after clearing a stall, per the spec).
        var csw = [UInt8](repeating: 0, count: 13)
        rc = msk_usb_bulk(usb, 1, &csw, 13, &moved, timeout)
        if rc != 0 {
            msk_usb_clear_stall(usb, 1)
            rc = msk_usb_bulk(usb, 1, &csw, 13, &moved, timeout)
        }
        guard rc == 0 else {
            msk_usb_reset_recovery(usb)
            throw SmartError("USB device gave no status: \(name(rc))")
        }
        guard moved == 13, csw[0...3] == [0x55, 0x53, 0x42, 0x53] else {
            msk_usb_reset_recovery(usb)
            throw SmartError("USB device returned a malformed status")
        }
        result.status = csw[12]
        log("status \(result.status), \(result.data.count) byte(s)")
        if result.status == 2 {
            msk_usb_reset_recovery(usb)
            throw SmartError("USB device reported a phase error")
        }
        return result
    }
}
