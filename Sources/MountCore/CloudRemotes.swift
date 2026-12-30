import Foundation

/// Local account discovery is explicit and short-lived. Never read a config
/// file or expose descriptions, paths, tokens or the helper's diagnostics.
package enum CloudRemotes {
  private static let worker = DispatchQueue(label: "Mountly.remotes.list", qos: .userInitiated)
  static let limit = 1 << 20

  private struct Record: Decodable { let name: String, type: String }

  /// A private login owns a single section. Do not filter duplicates or
  /// unrelated sections when establishing that a file can be retired.
  static func containsOnly(_ remote: String, type: String, in data: Data) -> Bool {
    guard data.count <= 4096, let entries = try? JSONDecoder().decode([Record].self, from: data),
      entries.count == 1, let entry = entries.first
    else { return false }
    return entry.name.utf8.elementsEqual(remote.utf8) && entry.type == type
  }

  package static func names(for provider: Provider) async throws -> [String] {
    try await names(for: provider) {
      try query(Helper.installed("rclone"))
    }
  }

  @concurrent static func names(
    for provider: Provider, read: @Sendable () throws -> Data
  ) async throws -> [String] {
    guard provider.cloud else { throw Failure(L("Protocolo incompatível.")) }
    return try await RecoveryIO.readCopy(on: worker) {
      let data = try read()
      try Task.checkCancellation()
      let result = try matching(provider, in: data)
      try Task.checkCancellation()
      return result
    }
  }

  static func query(_ binary: URL, config: URL? = nil) throws -> Data {
    var args = ["--ask-password=false"]
    if let config { args += ["--config", config.path] }
    args += ["listremotes", "--json"]
    return try Helper.run(binary, args, limit: limit, timeout: 8, cancellable: true)
  }

  /// Some helpers return case-insensitive matches even with --exact. Keep
  /// distinct case-sensitive accounts. Never select a duplicate name.
  static func matching(_ provider: Provider, in data: Data) throws -> [String] {
    guard let expected = provider.rcloneType else { throw Failure(L("Protocolo incompatível.")) }
    guard data.count <= limit, let raw = try? JSONDecoder().decode([Record].self, from: data)
    else { throw Failure(L("Não foi possível ler a lista de remotos do rclone.")) }
    var seen = Set<String>()
    var ambiguous = Set<String>()
    var names = [String]()
    for (i, record) in raw.enumerated() {
      if i.isMultiple(of: 64) { try Task.checkCancellation() }
      guard seen.insert(record.name).inserted else {
        ambiguous.insert(record.name)
        continue
      }
      if record.type == expected, Profile.isRemoteName(record.name) { names.append(record.name) }
    }
    names.removeAll { ambiguous.contains($0) }
    return names.sorted()
  }
}
