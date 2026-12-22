// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kinesis",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Kinesis", targets: ["Kinesis"])],
    targets: [
        .target(name: "KinesisCore"),
        // The air cello's music, playing, and sound. The sound is computed sample by sample,
        // so it is optimized in debug builds too.
        .target(name: "AirCello", dependencies: ["KinesisCore"], swiftSettings: [.unsafeFlags(["-O"])]),
        // Dev builds add experiments and developer tools, such as the practice lab. Debug
        // builds are dev builds, so tests keep them compiling. Release builds are dev
        // builds only with ./scripts/build.sh --dev.
        .executableTarget(name: "Kinesis", dependencies: ["KinesisCore", "AirCello"], resources: [.process("Resources")],
                          swiftSettings: [.define("KINESIS_DEV", .when(configuration: .debug))]),
        .testTarget(name: "KinesisCoreTests", dependencies: ["KinesisCore"]),
        .testTarget(name: "KinesisTests", dependencies: ["Kinesis", "KinesisCore", "AirCello"]),
        .testTarget(name: "AirCelloTests", dependencies: ["AirCello", "KinesisCore"]),
    ]
)
