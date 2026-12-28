import Foundation

/// Deliberately separate from Account and Profile. New credential fields never
/// become exportable just because they were added to a Codable model.
package struct ConnectionTemplate: Codable, Sendable {
  let format: Int
  let name: String, kind: Provider, server: String, port: Int, root: String, bucket: String,
    region: String
  let ttl: Int, bandwidth: Int

  package init(_ p: Profile) {
    format = 1
    name = p.name
    kind = p.kind
    server = p.kind.cloud ? "" : p.host
    port = p.port
    root = p.kind == .crypt ? "" : p.root
    bucket = p.kind == .s3 ? p.bucket : ""
    region = p.kind == .s3 ? p.region : "us-east-1"
    ttl = p.ttl
    bandwidth = p.bandwidth
  }
  package func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self)
  }
  package static func read(_ data: Data) throws -> Account {
    guard data.count <= 65536, let t = try? JSONDecoder().decode(Self.self, from: data),
      t.format == 1, t.kind != .crypt || (t.root.isEmpty && t.server.isEmpty),
      validComponent(t.name), t.server.utf8.count <= 253, t.root.utf8.count <= 4096,
      t.server.isEmpty || t.server.wholeMatch(of: /[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*/) != nil,
      (1...65535).contains(t.port) || (t.port == 0 && (t.kind.cloud || t.kind == .demo))
    else { throw Failure(L("Modelo de conexão inválido.")) }
    _ = try pathParts(t.root)
    var p = Profile()
    p.name = t.name
    p.kind = t.kind
    p.host = t.kind.cloud ? "" : t.server
    p.port = t.port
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
