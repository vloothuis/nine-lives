// Verify the exact appcast and archive bytes against the key shipped to users.
import CryptoKit
import Foundation

let args = CommandLine.arguments
let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: args[1])), format: nil) as! [String: Any]
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: info["SUPublicEDKey"] as! String)!)
let feed = try Data(contentsOf: URL(fileURLWithPath: args[2]))
let archive = URL(fileURLWithPath: args[3])
let dmg = try Data(contentsOf: archive, options: .mappedIfSafe)
let xml = try XMLDocument(data: feed, options: .nodeLoadExternalEntitiesNever)
let enclosure = try xml.nodes(forXPath: "/rss/channel/item/enclosure").first as? XMLElement
let marker = Data("<!-- sparkle-signatures:\nedSignature: ".utf8)
guard let block = feed.range(of: marker, options: .backwards),
      let feedSignature = Data(base64Encoded: String(decoding: feed[block.upperBound...].prefix { $0 != 10 }, as: UTF8.self)),
      key.isValidSignature(feedSignature, for: feed.prefix(block.lowerBound)),
      let enclosure, let signature = Data(base64Encoded: enclosure.attribute(forName: "sparkle:edSignature")?.stringValue ?? ""),
      key.isValidSignature(signature, for: dmg),
      enclosure.attribute(forName: "length")?.stringValue == String(dmg.count),
      let version = info["CFBundleVersion"] as? String,
      try xml.nodes(forXPath: "/rss/channel/item/sparkle:version").first?.stringValue == version,
      try xml.nodes(forXPath: "/rss/channel/sparkle:bundleIdentifier").first?.stringValue == info["CFBundleIdentifier"] as? String,
      enclosure.attribute(forName: "url")?.stringValue == "https://github.com/vloothuis/nine-lives/releases/download/v\(version)/\(archive.lastPathComponent)"
else {
    print("Invalid update feed or disk image")
    exit(1)
}
print("Verified signed feed and \(archive.lastPathComponent)")
