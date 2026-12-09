// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

#include "CSmartKit.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libusb.h>

struct msk_usb {
    libusb_context *context;
    libusb_device_handle *handle;
    int interface;
    int claimed;
    int detached;
    uint8_t ep_in;
    uint8_t ep_out;
};

static void fail(char *error, size_t size, const char *what, int code) {
    if (code)
        snprintf(error, size, "%s: %s", what, libusb_strerror(code));
    else
        snprintf(error, size, "%s", what);
}

// macOS location IDs hold the bus in the top byte and one port per nibble below it.
static int at_location(libusb_device *device, uint32_t location) {
    uint8_t want[8], have[8];
    int n = 0;
    for (int shift = 20; shift >= 0; shift -= 4) {
        uint8_t port = (location >> shift) & 0xf;
        if (!port) break;
        want[n++] = port;
    }
    int got = libusb_get_port_numbers(device, have, 8);
    return got == n && memcmp(want, have, (size_t)n) == 0
        && libusb_get_bus_number(device) == (location >> 24);
}

// Finds the Bulk-Only Transport alternate setting (class 8, protocol 0x50).
static int find_bot(libusb_device *device, int *interface, int *alt,
                    uint8_t *ep_in, uint8_t *ep_out) {
    struct libusb_config_descriptor *config = NULL;
    if (libusb_get_active_config_descriptor(device, &config) != 0
        && libusb_get_config_descriptor(device, 0, &config) != 0)
        return 0;
    int found = 0;
    for (int i = 0; i < config->bNumInterfaces && !found; i++) {
        const struct libusb_interface *intf = &config->interface[i];
        for (int a = 0; a < intf->num_altsetting && !found; a++) {
            const struct libusb_interface_descriptor *d = &intf->altsetting[a];
            if (d->bInterfaceClass != 0x08 || d->bInterfaceProtocol != 0x50) continue;
            uint8_t in = 0, out = 0;
            for (int e = 0; e < d->bNumEndpoints; e++) {
                const struct libusb_endpoint_descriptor *ep = &d->endpoint[e];
                if ((ep->bmAttributes & 0x03) != LIBUSB_TRANSFER_TYPE_BULK) continue;
                if (ep->bEndpointAddress & 0x80) in = ep->bEndpointAddress;
                else out = ep->bEndpointAddress;
            }
            if (in && out) {
                *interface = d->bInterfaceNumber;
                *alt = d->bAlternateSetting;
                *ep_in = in;
                *ep_out = out;
                found = 1;
            }
        }
    }
    libusb_free_config_descriptor(config);
    return found;
}

msk_usb *msk_usb_open(uint16_t vendor, uint16_t product, uint32_t location,
                      char *error, size_t error_size) {
    msk_usb *usb = calloc(1, sizeof(*usb));
    int rc = libusb_init(&usb->context);
    if (rc) {
        fail(error, error_size, "Could not start libusb", rc);
        free(usb);
        return NULL;
    }

    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(usb->context, &list);
    libusb_device *match = NULL, *fallback = NULL;
    int same = 0;
    for (ssize_t i = 0; i < count; i++) {
        struct libusb_device_descriptor d;
        if (libusb_get_device_descriptor(list[i], &d) || d.idVendor != vendor
            || d.idProduct != product)
            continue;
        same++;
        fallback = list[i];
        if (at_location(list[i], location)) match = list[i];
    }
    if (!match && same == 1) match = fallback;
    if (!match) {
        fail(error, error_size, "USB device not found", 0);
        goto failed;
    }

    int alt = 0;
    if (!find_bot(match, &usb->interface, &alt, &usb->ep_in, &usb->ep_out)) {
        fail(error, error_size, "The USB device does not offer the Bulk-Only Transport protocol", 0);
        goto failed;
    }

    rc = libusb_open(match, &usb->handle);
    if (rc) {
        fail(error, error_size, "Could not open the USB device", rc);
        goto failed;
    }
    libusb_free_device_list(list, 1);
    list = NULL;

    // On macOS this captures the whole device from the kernel drivers.
    rc = libusb_detach_kernel_driver(usb->handle, usb->interface);
    if (rc && rc != LIBUSB_ERROR_NOT_FOUND) {
        fail(error, error_size, "Could not take the USB device from macOS", rc);
        goto failed;
    }
    usb->detached = rc == 0;

    // A captured device comes back unconfigured, whatever libusb has cached,
    // and its interfaces take a moment to appear after it is configured.
    rc = libusb_set_configuration(usb->handle, 1);
    if (rc) {
        fail(error, error_size, "Could not configure the USB device", rc);
        goto failed;
    }
    for (int attempt = 0; attempt < 5; attempt++) {
        rc = libusb_claim_interface(usb->handle, usb->interface);
        if (rc == 0) break;
        usleep(200000);
    }
    if (rc) {
        // macOS privacy protection treats a USB storage interface as a
        // removable volume, and refuses even root without that permission.
        snprintf(error, error_size,
                 "macOS would not let mac-smartctl open the drive's USB storage interface (%s).\n"
                 "This is the \"Removable Volumes\" privacy permission. Run mac-smartctl from Terminal\n"
                 "(not from a script or over SSH) and allow the prompt, or switch on Removable\n"
                 "Volumes or Full Disk Access for your terminal app in\n"
                 "System Settings > Privacy & Security.",
                 libusb_strerror(rc));
        goto failed;
    }
    usb->claimed = 1;
    rc = libusb_set_interface_alt_setting(usb->handle, usb->interface, alt);
    if (rc) {
        fail(error, error_size, "Could not select the Bulk-Only Transport setting", rc);
        goto failed;
    }
    return usb;

failed:
    if (list) libusb_free_device_list(list, 1);
    msk_usb_close(usb);
    return NULL;
}

int msk_usb_bulk(msk_usb *usb, int in, uint8_t *buffer, int length, int *moved,
                 unsigned timeout_ms) {
    *moved = 0;
    return libusb_bulk_transfer(usb->handle, in ? usb->ep_in : usb->ep_out, buffer, length,
                                moved, timeout_ms);
}

int msk_usb_clear_stall(msk_usb *usb, int in) {
    return libusb_clear_halt(usb->handle, in ? usb->ep_in : usb->ep_out);
}

void msk_usb_reset_recovery(msk_usb *usb) {
    libusb_control_transfer(usb->handle, 0x21, 0xff, 0, (uint16_t)usb->interface, NULL, 0, 5000);
    libusb_clear_halt(usb->handle, usb->ep_in);
    libusb_clear_halt(usb->handle, usb->ep_out);
}

const char *msk_usb_error_name(int code) {
    return libusb_strerror(code);
}

void msk_usb_close(msk_usb *usb) {
    if (!usb) return;
    if (usb->handle) {
        if (usb->claimed) libusb_release_interface(usb->handle, usb->interface);
        if (usb->detached) libusb_attach_kernel_driver(usb->handle, usb->interface);
        libusb_close(usb->handle);
    }
    if (usb->context) libusb_exit(usb->context);
    free(usb);
}
