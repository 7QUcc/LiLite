import Foundation
import XCTest
@testable import PiliArchive

final class IPAArchiveTests: XCTestCase {
  func testPackAndExtractRoundTrip() throws {
    let fm = FileManager.default
    let work = fm.temporaryDirectory.appendingPathComponent("IPAArchiveTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: work) }

    let payload = work.appendingPathComponent("src/Payload/PiliNative.app", isDirectory: true)
    try fm.createDirectory(at: payload, withIntermediateDirectories: true)

    let info: [String: Any] = [
      "CFBundleIdentifier": "com.liuliuya.PiliNative",
      "CFBundleDisplayName": "轻哩",
      "CFBundleShortVersionString": "1.0.71",
      "CFBundleVersion": "100",
      "CFBundleExecutable": "PiliNative",
    ]
    let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try infoData.write(to: payload.appendingPathComponent("Info.plist"))
    try Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: payload.appendingPathComponent("PiliNative"))

    let ipaURL = work.appendingPathComponent("test.ipa")
    try IPAArchive.pack(
      payloadRoot: work.appendingPathComponent("src", isDirectory: true),
      to: ipaURL,
      compress: true
    )
    XCTAssertTrue(fm.fileExists(atPath: ipaURL.path))

    let extracted = work.appendingPathComponent("out", isDirectory: true)
    let meta = try IPAArchive.extract(from: ipaURL, to: extracted)
    XCTAssertEqual(meta.bundleIdentifier, "com.liuliuya.PiliNative")
    XCTAssertEqual(meta.displayName, "轻哩")
    XCTAssertEqual(meta.shortVersion, "1.0.71")
    XCTAssertEqual(meta.bundleVersion, "100")
    XCTAssertEqual(meta.executableName, "PiliNative")
    XCTAssertTrue(fm.fileExists(atPath: meta.executableURL.path))
  }
}
