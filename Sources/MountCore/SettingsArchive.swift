import CryptoKit
import Foundation

/// The export schema has no Account or Profile fields. New credentials added
/// to a provider cannot become portable through automatic Codable synthesis.
package struct SettingsArchive: Codable, Sendable {
  package struct Connection: Codable, Sendable {
    private let template: ConnectionTemplate
    package let favorites: [String]
    package let automatic: Bool
    package let restricted: Bool
    package let networkRule: MountNetwork?
    package let wifi: String?
    let local: Bool
    let largeCatalog: Bool?
    let groupLargeFolders: Bool?
    package var name: String { template.name }
    package var location: String {
      let target = template.kind == .s3 ? template.bucket : template.server
      return target + (template.root.isEmpty ? "" : "/" + template.root)
    }
    package var kind: Provider { template.kind }
    package init(_ profile: Profile, favorites: [String], includeNetworks: Bool) {
      template = ConnectionTemplate(profile)
      self.favorites = profile.kind == .crypt ? [] : favorites
      automatic = profile.auto
      restricted = profile.wifiRequired
      networkRule = profile.networkRule
      wifi = includeNetworks && profile.wifiRequired ? profile.wifi : nil
      local = profile.usesLocalDisk
      largeCatalog = profile.usesLargeCatalog ? true : nil
      groupLargeFolders = profile.usesLargeCatalog ? profile.groupLargeFolders : nil
    }
    package func draft() throws -> Account {
      var account = try ConnectionTemplate.read(template.encoded())
      let p = account.profile
      guard !p.name.hasPrefix("."), !p.name.contains(":"), p.name.utf8.count <= 100,
        (0...86400).contains(p.ttl), (0...10_485_760).contains(p.bandwidth),
        (wifi?.utf8.count ?? 0) <= 32, wifi?.rangeOfCharacter(from: .controlCharacters) == nil,
        p.kind != .crypt || favorites.isEmpty,
        favorites.count <= 4096, Set(favorites).count == favorites.count
      else { throw SettingsArchive.invalid }
      for path in favorites {
        guard !path.isEmpty, try pathParts(path).joined(separator: "/") == path else {
          throw SettingsArchive.invalid
        }
      }
      // Settings that initiate network activity require a fresh opt-in.
      account.profile.auto = false
      account.profile.wifi = wifi
      account.profile.networkRule = networkRule
      account.profile.localDisk = local && !p.kind.native
      guard largeCatalog != true || (local && p.kind.supportsLargeCatalog && p.readOnly) else {
        throw SettingsArchive.invalid
      }
      account.profile.largeCatalog = largeCatalog
      if largeCatalog == true { account.profile.groupLargeFolders = groupLargeFolders }
      return account
    }
    package func matches(_ restored: Profile) -> Bool {
      let other = ConnectionTemplate(restored)
      return other.kind == template.kind && other.server.utf8.elementsEqual(template.server.utf8)
        && other.port == template.port && restored.root.utf8.elementsEqual(template.root.utf8)
        && other.region == template.region && other.bucket == template.bucket
    }
  }
  private struct File: Codable {
    let version: Int
    let content: SettingsArchive
    let checksum: Data
  }
  package static let defaults = [
    "idle": 30, "ttl": 15, "rate": 0, "cache": 0, "diskMiB": 0, "reserveGiB": 1, "cacheDays": 0,
  ]
  package let performance: [String: Int]
  package let connections: [Connection]
  private static let maxBytes = 4 << 20
  private static var invalid: Failure { Failure(L("Backup inválido ou incompleto.")) }
  package init(connections: [Connection], performance: [String: Int]) throws {
    self.connections = connections
    self.performance = performance
    try validate()
  }
  private func validate() throws {
    guard connections.count <= 512, Set(performance.keys) == Set(Self.defaults.keys),
      (5...600).contains(performance["idle"] ?? 0), (5...300).contains(performance["ttl"] ?? 0),
      [0, 1024, 5120, 10240, 25600, 51200].contains(performance["rate"] ?? -1),
      [0, 64, 256, 512, 1024, 2048, 4096].contains(performance["cache"] ?? -1),
      [0, 128, 512, 1024, 4096, 8192].contains(performance["diskMiB"] ?? -1),
      [1, 2, 5, 10, 20, 50].contains(performance["reserveGiB"] ?? -1),
      [0, 1, 7, 30].contains(performance["cacheDays"] ?? -1)
    else { throw Self.invalid }
    for connection in connections { _ = try connection.draft() }
  }
  private static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }
  private func digest() throws -> Data { Data(SHA256.hash(data: try Self.encoder.encode(self))) }
  package func encoded() throws -> Data {
    try validate()
    let file = File(version: 1, content: self, checksum: try digest())
    let data = try Self.encoder.encode(file)
    guard data.count <= Self.maxBytes else { throw Self.invalid }
    return data
  }
  package static func read(_ data: Data) throws -> Self {
    guard data.count <= maxBytes, let file = try? JSONDecoder().decode(File.self, from: data),
      file.version == 1, file.checksum == (try file.content.digest())
    else { throw invalid }
    try file.content.validate()
    return file.content
  }
  package static func open(_ url: URL) throws -> Self {
    guard url.isFileURL else { throw invalid }
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw invalid }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var attr = stat()
    guard fstat(fd, &attr) == 0, attr.st_mode & S_IFMT == S_IFREG, attr.st_size <= maxBytes,
      let data = try file.read(upToCount: maxBytes + 1), data.count == attr.st_size
    else { throw invalid }
    return try read(data)
  }
  package func save(_ url: URL) throws {
    guard url.isFileURL else { throw Self.invalid }
    let data = try encoded()
    let temp = url.deletingLastPathComponent().appendingPathComponent(
      ".Mountly-" + UUID().uuidString)
    let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Self.invalid }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer {
      try? file.close()
      unlink(temp.path)
    }
    try file.write(contentsOf: data)
    try file.synchronize()
    guard try Self.open(temp).digest() == digest() else { throw Self.invalid }
    try Task.checkCancellation()
    guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0
    else { throw Failure(L("Escolha um nome novo para a cópia.")) }
  }
}
