import CryptoKit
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
  func count(for profile: Profile) -> Int {
    guard let root = try? Target(profile, "") else { return 0 }
    return lock.withLock { active.values.count { $0.contains(where: root.overlaps) } }
  }
  func release(_ id: UUID) { lock.withLock { active[id] = nil } }
}

extension Remote {
  // On servers with no conditional rename, each contender owns a *different*
  // empty directory. A successful MKD alone is insufficient on servers where
  // it is idempotent. Require an uncached listing showing only our claim.
  // Two contenders can both fail safely. Never steal a sleeping peer's claim.
  func reserveNames(
    _ paths: [String], owner: UUID? = nil, check: () throws -> Void = {}
  ) throws -> [String] {
    try reserveNames(paths, owner: owner, check: check) { try list($0) }
  }

  /// The reader must fetch a fresh snapshot after the marker is created.
  /// No entry known before MKD is evidence of an exclusive reservation.
  func reserveNames(
    _ paths: [String], owner: UUID?, check: () throws -> Void,
    listAfterClaim: (String) throws -> [Entry]
  ) throws -> [String] {
    guard p.kind.usesRename else { return [] }
    var claims = [String]()
    do {
      for path in paths {
        guard !path.isEmpty else { throw Failure(L("Arquivo inválido.")) }
        let prefix = WriteLocations.prefix(path)
        let marker = WriteLocations.marker(path, claim: owner ?? UUID(), issuer: p.writerCode)
        let folder = parent(path)
        let claim = folder.appendingRemote(marker)
        try check()
        try mkdir(claim)
        claims.append(claim)
        try check()
        let visible = try listAfterClaim(folder).filter { $0.name.hasPrefix(prefix) }
        guard visible.count == 1, visible.first?.name == marker, visible.first?.directory == true
        else {
          if let other = visible.first(where: { $0.name != marker }),
            let code = Profile.writerCode(in: other.name, prefix: prefix)
          {
            throw Failure(L("Reserva em uso. Confira o código da conexão de origem.") + " " + code, 412)
          }
          throw Failure(L("Outra operação está alterando este caminho. Verifique o servidor."), 412)
        }
      }
      return claims
    } catch {
      releaseNames(claims, check: check)
      throw error
    }
  }

  func releaseNames(_ claims: [String], check: () throws -> Void = {}) {
    // FTP RMD and SFTP rmdir never recurse. On connection loss leave any
    // unresolved marker for manual inspection, never delete a peer's marker.
    guard !claims.isEmpty else { return }
    // A cleanup command may need a fresh connection after an interrupted upload.
    // Do not leave that recovery connection attached to a failed session.
    let broken = handle == nil
    defer { if broken { disconnect() } }
    for claim in claims.reversed() {
      // An expired session must leave the marker for explicit review.
      guard (try? check()) != nil else { return }
      try? delete(claim, entry: Entry(name: claim, directory: true))
    }
  }
}
