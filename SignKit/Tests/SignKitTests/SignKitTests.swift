import Foundation
import XCTest
@testable import SignKit

final class SignKitTests: XCTestCase {
  private func makeProvisionData(
    name: String = "LiLite Wildcard",
    teamID: String = "ABCDE12345",
    appID: String = "ABCDE12345.*",
    allDevices: Bool = false,
    devices: [String] = ["00008110-001234567890001E"],
    expiresOffset: TimeInterval = 86_400 * 180,
    certDER: Data = Data([0x30, 0x82, 0x01, 0x02]),
    multicast: Bool = false
  ) throws -> Data {
    var entitlements: [String: Any] = [
      "application-identifier": appID,
      "com.apple.developer.team-identifier": teamID,
    ]
    if multicast {
      entitlements["com.apple.developer.networking.multicast"] = true
    }
    var dict: [String: Any] = [
      "Name": name,
      "UUID": "11111111-2222-3333-4444-555555555555",
      "AppIDName": "XC Wildcard",
      "TeamName": "Example Team",
      "TeamIdentifier": [teamID],
      "ApplicationIdentifierPrefix": [teamID],
      "CreationDate": Date(timeIntervalSinceNow: -86_400),
      "ExpirationDate": Date(timeIntervalSinceNow: expiresOffset),
      "DeveloperCertificates": [certDER],
      "Entitlements": entitlements,
    ]
    if allDevices {
      dict["ProvisionsAllDevices"] = true
    } else {
      dict["ProvisionedDevices"] = devices
    }
    let xml = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    // Simulate CMS ASN.1 wrapper bytes before and after the XML plist.
    return Data([0x30, 0x82, 0x00, 0x10]) + xml + Data([0x00, 0x01, 0x02])
  }

  func testParseWildcardProfile() throws {
    let certDER = Data([0x30, 0x82, 0x01, 0x22])
    let raw = try makeProvisionData(certDER: certDER, multicast: true)
    let profile = try ProvisioningProfile(data: raw)

    XCTAssertEqual(profile.name, "LiLite Wildcard")
    XCTAssertEqual(profile.primaryTeamIdentifier, "ABCDE12345")
    XCTAssertEqual(profile.bundleIdentifierPattern, "*")
    XCTAssertTrue(profile.isWildcard)
    XCTAssertTrue(profile.hasMulticastEntitlement)
    XCTAssertFalse(profile.isExpired())
    XCTAssertGreaterThan(profile.daysRemaining(), 170)
    XCTAssertTrue(profile.supports(bundleIdentifier: "com.liuliuya.PiliNative"))
    XCTAssertTrue(profile.supports(bundleIdentifier: "com.example.custom"))
    XCTAssertTrue(profile.containsCertificate(der: certDER))
    XCTAssertFalse(profile.containsCertificate(der: Data([0x01, 0x02])))
    XCTAssertEqual(profile.kind, .adHocOrDevelopment(deviceCount: 1))
  }

  func testParseExplicitAndPrefixProfiles() throws {
    let explicitRaw = try makeProvisionData(appID: "ABCDE12345.com.liuliuya.PiliNative", allDevices: true)
    let explicit = try ProvisioningProfile(data: explicitRaw)
    XCTAssertFalse(explicit.isWildcard)
    XCTAssertEqual(explicit.kind, .enterprise)
    XCTAssertTrue(explicit.supports(bundleIdentifier: "com.liuliuya.PiliNative"))
    XCTAssertFalse(explicit.supports(bundleIdentifier: "com.liuliuya.Other"))

    let prefixRaw = try makeProvisionData(appID: "ABCDE12345.com.liuliuya.*")
    let prefix = try ProvisioningProfile(data: prefixRaw)
    XCTAssertTrue(prefix.isWildcard)
    XCTAssertTrue(prefix.supports(bundleIdentifier: "com.liuliuya.PiliNative"))
    XCTAssertFalse(prefix.supports(bundleIdentifier: "com.other.PiliNative"))
  }

  func testExpiredProfileDetected() throws {
    let raw = try makeProvisionData(expiresOffset: -3600)
    let profile = try ProvisioningProfile(data: raw)
    XCTAssertTrue(profile.isExpired())
    XCTAssertEqual(profile.daysRemaining(), 0)
  }

  func testOTAManifestAndLinks() throws {
    let pkgURL = URL(string: "http://127.0.0.1:45678/abc.ipa")!
    let plistData = try OTAManifest.makePlist(
      bundleIdentifier: "com.liuliuya.PiliNative",
      bundleVersion: "1.0.71",
      title: "轻哩",
      packageURL: pkgURL
    )
    let decoded = try PropertyListSerialization.propertyList(
      from: plistData, options: [], format: nil) as? [String: Any]
    let items = decoded?["items"] as? [[String: Any]]
    let metadata = items?.first?["metadata"] as? [String: Any]
    XCTAssertEqual(metadata?["bundle-identifier"] as? String, "com.liuliuya.PiliNative")
    XCTAssertEqual(metadata?["bundle-version"] as? String, "1.0.71")
    XCTAssertEqual(metadata?["title"] as? String, "轻哩")

    let relay = try XCTUnwrap(
      OTAManifest.relayManifestURL(
        bundleIdentifier: "com.liuliuya.PiliNative",
        title: "轻哩",
        bundleVersion: "1.0.71",
        packageURL: pkgURL
      )
    )
    XCTAssertEqual(relay.scheme, "https")
    XCTAssertEqual(relay.host, "api.palera.in")

    let itms = try XCTUnwrap(OTAManifest.itmsServicesURL(manifestURL: relay))
    XCTAssertTrue(itms.absoluteString.hasPrefix("itms-services://?action=download-manifest&url=https%3A%2F%2F"))
    XCTAssertNil(OTAManifest.itmsServicesURL(manifestURL: URL(string: "http://127.0.0.1/test.plist")!))
  }
}
