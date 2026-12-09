// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

#ifndef CSMARTKIT_H
#define CSMARTKIT_H

#include <stdint.h>
#include <IOKit/IOKitLib.h>

// Native SMART access through Apple's IOKit SMART plug-ins.
// Both functions return 0 (kIOReturnSuccess) or an IOReturn error code.

// Reads the NVMe Identify Controller data (4096 bytes) and the
// SMART / Health Information log page (512 bytes).
int msk_nvme_read(io_service_t service, uint8_t *identify4096, uint8_t *smartlog512);

// Reads ATA IDENTIFY DEVICE data, SMART attribute data and SMART thresholds
// (512 bytes each). *failing is 1 if the drive reports a threshold-exceeded
// condition, 0 if not, -1 if the drive would not say.
int msk_ata_read(io_service_t service, uint8_t *identify512, uint8_t *data512,
                 uint8_t *thresholds512, int *failing);

// --- Direct USB mass-storage access (libusb) ---------------------------------

typedef struct msk_usb msk_usb;

// Takes the USB device away from the macOS storage driver (needs root) and
// opens its Bulk-Only Transport interface. `location` is the IOKit locationID,
// used to tell identical devices apart. On failure returns NULL and writes a
// message to `error`.
msk_usb *msk_usb_open(uint16_t vendor, uint16_t product, uint32_t location,
                      char *error, size_t error_size);

// One bulk transfer on the in or out endpoint. Returns 0 or a libusb error
// code (-9 is a stalled endpoint, -7 a timeout); *moved gets the byte count.
int msk_usb_bulk(msk_usb *usb, int in, uint8_t *buffer, int length, int *moved,
                 unsigned timeout_ms);
int msk_usb_clear_stall(msk_usb *usb, int in);
// Bulk-Only Mass Storage Reset, then clears both endpoints.
void msk_usb_reset_recovery(msk_usb *usb);
const char *msk_usb_error_name(int code);
// Hands the device back to macOS.
void msk_usb_close(msk_usb *usb);

#endif
