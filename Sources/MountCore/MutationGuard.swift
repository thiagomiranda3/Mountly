import Foundation

/// One process can mount overlapping prefixes with different profile IDs.
/// Hold a reservation across all awaits, including the final read-back.
/// File operations on unrelated paths and all reads are independent.
final class MutationGuard: @unchecked Sendable {
  static let shared = MutationGuard()
  private struct Target {
    let host: String
    let port: Int
    let bucket: String
    let components: [String]
    init(_ profile: Profile, _ path: String) throws {
      host = profile.endpoint.lowercased()
      port = profile.port
      bucket = profile.kind == .s3 ? profile.bucket : ""
      components = try pathParts(profile.path(path)).map { $0.uppercased() }
    }
    func overlaps(_ other: Target) -> Bool {
      host == other.host && port == other.port && bucket == other.bucket
        && (components.starts(with: other.components) || other.components.starts(with: components))
    }
  }
  private let lock = NSLock()
  private var active = [UUID: [Target]]()

  func reserve(_ profile: Profile, _ paths: [String]) throws -> UUID {
    let targets = try paths.map { try Target(profile, $0) }
    return try lock.withLock {
      for busy in active.values.flatMap({ $0 }) where targets.contains(where: busy.overlaps) {
        throw Failure(L("Outra operação está alterando este caminho. Verifique o servidor."), 412)
      }
      let id = UUID()
      active[id] = targets
      return id
    }
  }
  func release(_ id: UUID) { lock.withLock { active[id] = nil } }
}
