// swift-tools-version: 5.10
import PackageDescription

let package = Package(
  name: "SignKit",
  platforms: [.iOS(.v17), .macOS(.v13)],
  products: [
    .library(name: "SignKit", targets: ["SignKit"])
  ],
  dependencies: [
    .package(url: "https://github.com/krzyzanowskim/OpenSSL", exact: "3.3.3001")
  ],
  targets: [
    .target(
      name: "ZsignC",
      dependencies: [
        .product(name: "OpenSSL", package: "OpenSSL")
      ],
      path: "Sources/ZsignC",
      sources: [
        "src/archo.cpp",
        "src/bundle.cpp",
        "src/macho.cpp",
        "src/openssl.cpp",
        "src/signing.cpp",
        "src/common/base64.cpp",
        "src/common/fs.cpp",
        "src/common/json.cpp",
        "src/common/log.cpp",
        "src/common/sha.cpp",
        "src/common/timer.cpp",
        "src/common/util.cpp",
        "swift/utils.mm",
        "swift/zsign.mm",
      ],
      publicHeadersPath: "src/include",
      cxxSettings: [
        .headerSearchPath("src"),
        .headerSearchPath("src/common"),
      ],
      linkerSettings: [
        .linkedFramework("OpenSSL")
      ]
    ),
    .target(
      name: "SignKit",
      dependencies: ["ZsignC"],
      path: "Sources/SignKit"
    ),
    .testTarget(
      name: "SignKitTests",
      dependencies: ["SignKit"],
      path: "Tests/SignKitTests"
    ),
  ],
  cxxLanguageStandard: .cxx17
)
