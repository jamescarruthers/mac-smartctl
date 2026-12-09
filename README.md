# mac-smartctl

Reads the SMART health data of drives on a Mac, **including drives in USB
enclosures**, from the command line. It behaves like
[`smartctl`](https://www.smartmontools.org): the same options, the same report
layout, the same JSON keys and the same exit status.

Example output:

```
$ sudo mac-smartctl -a /dev/disk7
mac-smartctl 1.0.0 [Darwin 27.2.0 arm64]
SMART data reader for macOS, in the style of smartctl

=== START OF INFORMATION SECTION ===
Model Number:                       SAMSUNG MZVLB256HAHQ-000L7
Serial Number:                      S41GNX0K000000
Firmware Version:                   0L2QEXD7
PCI Vendor/Subsystem ID:            0x144d
IEEE OUI Identifier:                0x002538
Total NVM Capacity:                 256,060,514,304 [256 GB]
Controller ID:                      4
Number of Namespaces:               1
Namespace 1 Size/Capacity:          256,060,514,304 [256 GB]
Local Time is:                      Tue Dec  8 22:41:07 2026 GMT

=== START OF SMART DATA SECTION ===
SMART overall-health self-assessment test result: PASSED

SMART/Health Information (NVMe Log 0x02, NSID 0xffffffff)
Critical Warning:                   0x00
Temperature:                        30 Celsius
Available Spare:                    100%
Available Spare Threshold:          10%
Percentage Used:                    0%
Data Units Read:                    5,078,125 [2.60 TB]
Data Units Written:                 6,640,625 [3.40 TB]
Host Read Commands:                 41,203,117
Host Write Commands:                77,410,932
Controller Busy Time:               212
Power Cycles:                       2,056
Power On Hours:                     435
Unsafe Shutdowns:                   18
Media and Data Integrity Errors:    0
Error Information Log Entries:      67
```

## Why

On macOS, `smartctl` cannot read a drive in a USB enclosure. macOS has no SCSI
pass-through for disks, so the usual answer is a third-party kernel extension,
which Apple Silicon Macs make hard to install. mac-smartctl needs no kernel
extension: it borrows the USB device from macOS for a few seconds and talks to
the enclosure itself.

For internal and Thunderbolt drives it does what `smartctl` does, through
Apple's own SMART interfaces.

## Install

### Download

Get the zip from the [latest release](https://github.com/jamescarruthers/mac-smartctl/releases/latest).
It holds one universal binary for Apple silicon and Intel Macs, macOS 12 or
later, with libusb built in.

```
unzip mac-smartctl-*-macos-universal.zip
cd mac-smartctl-*-macos-universal
xattr -d com.apple.quarantine mac-smartctl 2>/dev/null
sudo install -m 755 mac-smartctl /usr/local/bin/mac-smartctl
```

The binary is not signed by an identified developer. The `xattr` line clears
the quarantine flag a browser download carries; without it macOS refuses to
run the file.

### Build from source

```
brew install libusb
git clone https://github.com/jamescarruthers/mac-smartctl.git
cd mac-smartctl
make build            # binary at .build/release/mac-smartctl
sudo make install     # copies it to /usr/local/bin
```

Needs macOS 12 or later and the Swift toolchain (Xcode or the Command Line
Tools). libusb is linked statically, so the binary does not need Homebrew to run.

`scripts/build-release.sh` builds the release zip: it compiles libusb from
source for both architectures and links it in.

## Use

```
mac-smartctl --scan                    list the drives and how each is reached
mac-smartctl -a /dev/disk0             all SMART information (the default)
mac-smartctl -H disk7                  health status only
mac-smartctl -i disk7                  identity only
mac-smartctl -A disk7                  attributes only
mac-smartctl -a -j disk7               JSON, with smartctl's key names
mac-smartctl -a -d sntrealtek disk7    force a device type
```

| Option | Meaning |
| --- | --- |
| `-a`, `--all`, `-x`, `--xall` | Everything mac-smartctl reads (`-i -H -A`) |
| `-i`, `--info` | Model, serial number, firmware, capacity |
| `-H`, `--health` | The drive's overall health verdict |
| `-A`, `--attributes` | NVMe health log, or the ATA attribute table |
| `-j`, `--json` | JSON output |
| `-d TYPE`, `--device=TYPE` | `auto`, `nvme`, `ata`, `sat`, `sntrealtek`, `sntasmedia`, `sntjmicron` |
| `--scan` | List the drives |
| `--force` | Unmount a USB drive even if files on it are open |
| `--debug` | Show the SCSI commands sent to a USB drive |

The device may be written `/dev/disk7`, `/dev/rdisk7` or `disk7`.

### Exit status

The same bits as `smartctl`:

| Bit | Value | Meaning |
| --- | --- | --- |
| 0 | 1 | Command line did not parse |
| 1 | 2 | Device open failed |
| 2 | 4 | A SMART command failed |
| 3 | 8 | SMART status says the disk is failing |
| 4 | 16 | A pre-fail attribute is at or below its threshold |
| 5 | 32 | An attribute is, or has been, at or below its threshold |

## USB drives

To read a drive in a USB enclosure, mac-smartctl:

1. unmounts the drive's volumes (it stops if files are open, unless `--force`);
2. takes the USB device away from the macOS storage driver;
3. sends the SMART commands to the enclosure, over USB Bulk-Only Transport;
4. hands the device back. macOS resets it and mounts the volumes again.

The drive is off-line for a few seconds. Two things are needed:

- **Root.** Run without `sudo`, mac-smartctl asks for it.
- **The Removable Volumes permission.** macOS guards USB storage with this
  privacy permission, and root does not override it. Run mac-smartctl from a
  terminal app and allow the prompt, or switch on Removable Volumes (or Full
  Disk Access) for the terminal in System Settings > Privacy & Security. Run
  from a script with no app behind it (cron, launchd, SSH), macOS refuses.

### Enclosures

| `-d` type | Drive | Bridge chips | Status |
| --- | --- | --- | --- |
| `sntrealtek` | NVMe | Realtek RTL9210, RTL9211, RTL9220 | Tested on hardware |
| `sat` | SATA | Most SATA bridges (SCSI/ATA Translation) | Tested against a simulated enclosure only |
| `sntasmedia` | NVMe | ASMedia ASM2362, ASM2364 | Not yet tested |
| `sntjmicron` | NVMe | JMicron JMS583, JMS586 | Not yet tested |

With `-d auto` mac-smartctl picks a type from the USB vendor ID and tries the
others if that fails. **Reports from other enclosures are welcome**: please
open an issue with the output of `sudo mac-smartctl -a --debug diskN`, whether it
worked or not. `LIBUSB_DEBUG=4` in the environment adds a full USB trace.

## Differences from smartctl

mac-smartctl reads health data only. It does not:

- run self-tests, or change any drive setting (nothing is written to the drive);
- read the error, self-test or other extended logs (`-l`, `-c`, and the extra
  parts of `-x`);
- carry smartctl's drive database, so vendor-specific ATA attributes keep their
  generic names and raw values are printed as plain numbers;
- read SCSI/SAS drives, RAID members, or more than the first drive of a
  multi-bay enclosure.

A few SATA bridges do not return the drive's own pass/fail verdict. mac-smartctl
then says so, and takes the result from the attributes and their thresholds.

USB flash drives and card readers have no SMART data. A USB drive cannot be
read while it holds the running system or while a virtual machine has it.

## Tests

`make test` runs the parsers and the enclosure protocols against a simulated
enclosure.

## Credits

The USB bridge command formats and the layout of Apple's NVMe SMART interface
were learned from [smartmontools](https://www.smartmontools.org), which is
also the model for the interface and output. mac-smartctl shares no code with it.
USB access uses [libusb](https://libusb.info) (LGPL-2.1).

## Licence

Copyright (C) 2026 James Carruthers.

mac-smartctl is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, either version 2 of the License, or (at your option) any later
version. It comes with ABSOLUTELY NO WARRANTY. See [LICENSE](LICENSE).
