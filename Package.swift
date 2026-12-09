// swift-tools-version:5.9
import PackageDescription
import Foundation

// libusb is linked statically, so the finished binary does not need Homebrew.
// Build needs it though:  brew install libusb
// LIBUSB_PREFIX points the build at another copy (the release script uses a
// universal one it builds from source).
let prefixes = [ProcessInfo.processInfo.environment["LIBUSB_PREFIX"]].compactMap { $0 }
    + ["/opt/homebrew", "/usr/local"]
let libusb = prefixes.first { FileManager.default.fileExists(atPath: $0 + "/lib/libusb-1.0.a") }
    ?? prefixes[0]

let package = Package(
    name: "mac-smartctl",
    platforms: [.macOS(.v12)],
    products: [.executable(name: "mac-smartctl", targets: ["macsmartctl"])],
    targets: [
        .target(
            name: "CSmartKit",
            cSettings: [.unsafeFlags(["-I" + libusb + "/include/libusb-1.0"])],
            linkerSettings: [
                // -w: Homebrew builds libusb for the newest macOS only, which makes the
                // linker warn about every object file.
                .unsafeFlags([libusb + "/lib/libusb-1.0.a", "-Xlinker", "-w"]),
                .linkedFramework("IOKit"), .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "macsmartctl",
            dependencies: ["CSmartKit"],
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .testTarget(name: "macsmartctlTests", dependencies: ["macsmartctl"]),
    ]
)
