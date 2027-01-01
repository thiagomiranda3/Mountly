import Foundation

/// Deliberately separate from Account and Profile. New credential fields never
/// become exportable just because they were added to a Codable model.
package struct ConnectionTemplate: Codable, Sendable {
  let format: Int
  let name: String, kind: Provider, server: String, port: Int, root: String, bucket: String,
    region: String
  let ttl: Int, bandwidth: Int
  let nfsMountPort: Int?
  let smbGuest: Bool?
  let listingTimeZone: String?

  package init(_ p: Profile) {
    format = 1
    name = p.name
    kind = p.kind
    server = p.kind.cloud ? "" : p.host
    port = p.port
    nfsMountPort = p.kind == .nfs ? p.nfsMountPort : nil
    smbGuest = p.kind == .smb && p.smbGuest == true ? true : nil
    listingTimeZone = p.kind.usesUnixListing ? p.listingTimeZone : nil
    root = p.kind == .crypt ? "" : p.root
    bucket = p.kind == .s3 ? p.bucket : ""
    region = p.kind == .s3 ? p.region : "us-east-1"
    ttl = p.ttl
    bandwidth = p.bandwidth
  }
  package func encoded() throws -> Data {
    _ = try kind.checkedListingZone(listingTimeZone)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self)
  }
  package static func read(_ data: Data) throws -> Account {
    guard data.count <= 65536, let t = try? JSONDecoder().decode(Self.self, from: data),
      t.format == 1, t.kind != .crypt || (t.root.isEmpty && t.server.isEmpty),
      validComponent(t.name), t.server.utf8.count <= 253, t.root.utf8.count <= 4096,
      t.server.isEmpty || t.server.wholeMatch(of: /[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*/) != nil,
      t.smbGuest != true || t.kind == .smb,
      t.nfsMountPort.map({ t.kind == .nfs && (1...65535).contains($0) }) ?? true,
      (1...65535).contains(t.port) || (t.port == 0 && (t.kind.cloud || t.kind == .demo))
    else { throw Failure(L("Modelo de conexão inválido.")) }
    _ = try pathParts(t.root)
    var p = Profile()
    p.name = t.name
    p.kind = t.kind
    p.host = t.kind.cloud ? "" : t.server
    p.port = t.port
    p.nfsMountPort = t.nfsMountPort
    p.smbGuest = t.smbGuest
    p.listingTimeZone = t.listingTimeZone
    _ = try t.kind.checkedListingZone(t.listingTimeZone)
    p.root = t.root
    if t.kind == .s3 {
      p.bucket = t.bucket
      p.region = t.region
    }
    p.ttl = t.ttl
    p.bandwidth = t.bandwidth
    return Account(p)
  }
}
