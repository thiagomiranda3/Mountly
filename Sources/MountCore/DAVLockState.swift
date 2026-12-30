import Foundation

/// No owner names, tokens or lock URLs cross the parser boundary. This
/// observation is advisory and cannot replace a write precondition.
package enum DAVLockState: Equatable, Sendable {
  case clear, locked, unsupported, incomplete

  static var lockedFailure: Failure {
    Failure(
      L(
        "O servidor WebDAV informou um bloqueio. Tente novamente depois que a edição for liberada."),
      423)
  }

  func requireWritable() throws {
    switch self {
    case .locked: throw Failure(lockedBeforeWriting: Self.lockedFailure.message)
    case .incomplete:
      throw Failure(L("Resposta de bloqueio WebDAV incompleta. A operação foi interrompida."), 502)
    case .clear, .unsupported: break
    }
  }
}

/// Optional, single-use part of a Depth 0 DAVListing. Only accept a
/// lockdiscovery at the requested property level, in the DAV namespace.
/// Do not collect characters in activelock, including the owner and token.
final class DAVLockReader {
  private var seen = false
  private var inGroup = false
  private var malformed = false
  private var active = false
  private var hasType = false
  private var hasWrite = false
  private var status: Int?

  var result: DAVLockState {
    guard seen, !malformed, !inGroup, let status else { return .incomplete }
    switch status {
    case 200: return active ? .locked : .clear
    case 423: return .locked
    case 404, 501: return active ? .incomplete : .unsupported
    default: return .incomplete
    }
  }

  func start(_ names: [String], namespace: String?) {
    if names.count == 5, names[1] == "response", names[2] == "propstat",
      names[3] == "prop", names[4] == "lockdiscovery"
    {
      if seen || namespace != "DAV:" { malformed = true }
      seen = true
      inGroup = true
      return
    }
    guard inGroup, names.count >= 6, names[4] == "lockdiscovery" else { return }
    switch names.count {
    case 6:
      guard names[5] == "activelock", namespace == "DAV:" else {
        malformed = true
        return
      }
      hasType = false
      hasWrite = false
    case 7 where names[6] == "locktype":
      if hasType || namespace != "DAV:" { malformed = true }
      hasType = true
    case 8 where names[6] == "locktype":
      if hasWrite || names[7] != "write" || namespace != "DAV:" { malformed = true }
      hasWrite = true
    case 9 where names[6] == "locktype": malformed = true
    default: break
    }
  }

  func characters(_ string: String, in names: [String]) {
    guard inGroup, names.count >= 5, names[4] == "lockdiscovery",
      names.count <= 6 || names[6] == "locktype"
    else { return }
    if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { malformed = true }
  }

  func end(_ field: String, in names: [String]) {
    if inGroup, field == "activelock", names.count == 5, names[4] == "lockdiscovery" {
      if !hasType || !hasWrite { malformed = true }
      active = true
    }
  }

  func finishGroup(_ code: Int) {
    guard inGroup else { return }
    status = code
    inGroup = false
  }
}

extension Remote {
  func davLock(_ path: String, matching entry: Entry) throws -> DAVLockState {
    guard p.kind == .dav, !entry.directory, let name = path.remoteName,
      name.utf8.elementsEqual(entry.name.utf8)
    else { throw Failure(L("Operação indisponível."), 405) }
    let reader = DAVLockReader()
    do {
      guard try davFileIfSupported(path, matching: entry, lock: reader) != nil else {
        return .unsupported
      }
      return reader.result
    } catch let failure as Failure where failure.status == 423 {
      return .locked
    } catch let failure as Failure where failure.status == 412 {
      throw Failure(
        L(
          "A versão do arquivo mudou. Confira a versão atual no servidor antes de consultar o bloqueio novamente."
        ), 412)
    } catch CatalogItem.unsupported {
      // An oversized reply is not an explicit refusal of PROPFIND.
      return .incomplete
    }
  }

  func requireDAVWriteAccess(_ path: String, matching entry: Entry) throws {
    guard p.kind == .dav, !entry.directory else { return }
    try davLock(path, matching: entry).requireWritable()
  }
}
