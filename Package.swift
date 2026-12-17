// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Scubadive",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Scubadive",
            path: "Sources/Scubadive",
            // A bare executable has no bundle, so the usage strings macOS asks for are linked into the binary.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", Context.packageDirectory + "/Info.plist"])]
        )
    ]
)
