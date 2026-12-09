// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 James Carruthers

#include "CSmartKit.h"

#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/ata/ATASMARTLib.h>

// The NVMe SMART plug-in interface is not in the public SDK headers. This
// layout matches Apple's NVMeSMARTLibExternal.h (as used by smartmontools).
#define kMSKNVMeSMARTUserClientTypeID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, 0xB1, 0x0B, \
    0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F)

#define kMSKNVMeSMARTInterfaceID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF, 0xBF, 0x95, \
    0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6)

typedef struct MSKNVMeSMARTInterface {
    IUNKNOWN_C_GUTS;
    UInt16 version;
    UInt16 revision;
    IOReturn (*SMARTReadData)(void *interface, void *smartLog);
    IOReturn (*GetIdentifyData)(void *interface, void *identify, unsigned int nsid);
    UInt64 reserved0;
    UInt64 reserved1;
    IOReturn (*GetLogPage)(void *interface, void *data, unsigned int logPageId,
                           unsigned int numDWords);
    UInt64 reserved[18];
} MSKNVMeSMARTInterface;

static IOReturn open_plugin(io_service_t service, CFUUIDRef type, CFUUIDRef iid,
                            IOCFPlugInInterface ***plugin, void **interface) {
    SInt32 score = 0;
    *plugin = NULL;
    *interface = NULL;
    IOReturn err = IOCreatePlugInInterfaceForService(service, type, kIOCFPlugInInterfaceID,
                                                     plugin, &score);
    if (err != kIOReturnSuccess || *plugin == NULL)
        return err ? err : kIOReturnError;
    HRESULT res = (**plugin)->QueryInterface(*plugin, CFUUIDGetUUIDBytes(iid), interface);
    if (res != S_OK || *interface == NULL) {
        IODestroyPlugInInterface(*plugin);
        *plugin = NULL;
        return kIOReturnUnsupported;
    }
    return kIOReturnSuccess;
}

int msk_nvme_read(io_service_t service, uint8_t *identify4096, uint8_t *smartlog512) {
    IOCFPlugInInterface **plugin;
    MSKNVMeSMARTInterface **ifp;
    IOReturn err = open_plugin(service, kMSKNVMeSMARTUserClientTypeID,
                               kMSKNVMeSMARTInterfaceID, &plugin, (void **)&ifp);
    if (err != kIOReturnSuccess)
        return err;

    memset(identify4096, 0, 4096);
    memset(smartlog512, 0, 512);
    err = (*ifp)->GetIdentifyData(ifp, identify4096, 0);
    if (err == kIOReturnSuccess)
        err = (*ifp)->SMARTReadData(ifp, smartlog512);

    (*ifp)->Release(ifp);
    IODestroyPlugInInterface(plugin);
    return err;
}

int msk_ata_read(io_service_t service, uint8_t *identify512, uint8_t *data512,
                 uint8_t *thresholds512, int *failing) {
    IOCFPlugInInterface **plugin;
    IOATASMARTInterface **ifp;
    IOReturn err = open_plugin(service, kIOATASMARTUserClientTypeID,
                               kIOATASMARTInterfaceID, &plugin, (void **)&ifp);
    if (err != kIOReturnSuccess)
        return err;

    memset(identify512, 0, 512);
    memset(data512, 0, 512);
    memset(thresholds512, 0, 512);
    *failing = -1;

    UInt32 got = 0;
    err = (*ifp)->GetATAIdentifyData(ifp, identify512, 512, &got);
    if (err == kIOReturnSuccess) {
        (*ifp)->SMARTEnableDisableOperations(ifp, true);
        err = (*ifp)->SMARTReadData(ifp, (ATASMARTData *)data512);
    }
    if (err == kIOReturnSuccess) {
        (*ifp)->SMARTReadDataThresholds(ifp, (ATASMARTDataThresholds *)thresholds512);
        Boolean exceeded = false;
        if ((*ifp)->SMARTReturnStatus(ifp, &exceeded) == kIOReturnSuccess)
            *failing = exceeded ? 1 : 0;
    }

    (*ifp)->Release(ifp);
    IODestroyPlugInInterface(plugin);
    return err;
}
