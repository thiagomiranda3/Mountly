import CryptoKit
import Foundation

/// Stored in TXT.rtf's sealed journal state only after the editor has
/// closed every member. Never search nearby drafts by name or timestamp.
struct FinderPackageReceipt: Sendable {
  static let prefix = "rtfd-save/1/"
  let state: String
  let identifiers: [String]

  static var invalid: Failure {
    Failure(
      L(
        "Não foi possível conferir o pacote completo. Preserve as pendências e salve os arquivos separadamente."
      ), 412)
  }

  private static func valid(_ identifier: String) -> Bool {
    UUID(uuidString: identifier)?.uuidString == identifier
  }

  init?(_ record: PendingUpload) {
    guard record.state.hasPrefix(Self.prefix), record.sealedUpload?.count == 32,
      record.state.utf8.count <= Self.prefix.utf8.count + 65 + FinderPackageSave.limit * 37,
      record.path.remoteName == "TXT.rtf", FinderPackageSave.proposedMember(record.path) != nil
    else { return nil }
    let values = record.state.dropFirst(Self.prefix.count).split(separator: "/", maxSplits: 1)
    guard values.count == 2, values[0].utf8.count == 64,
      values[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    let ids = values[1].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    guard (1...FinderPackageSave.limit).contains(ids.count),
      ids.contains(record.id.lastPathComponent), ids.allSatisfy(Self.valid),
      Set(ids).count == ids.count, ids == ids.sorted()
    else { return nil }
    identifiers = ids
    state = record.state
  }

  init(members: [PendingUpload]) throws {
    guard (1...FinderPackageSave.limit).contains(members.count),
      let text = members.first(where: { $0.path.remoteName == "TXT.rtf" }),
      let target = FinderPackageSave.proposedMember(text.path)
    else { throw Self.invalid }
    let root = text.id.deletingLastPathComponent()
    let ordered = members.sorted { $0.id.lastPathComponent < $1.id.lastPathComponent }
    var ids = [String]()
    var names = Set<String>()
    var digest = SHA256()
    for record in ordered {
      let id = record.id.lastPathComponent
      guard Self.valid(id), id != ids.last, record.id.deletingLastPathComponent() == root,
        let name = record.path.remoteName, validComponent(name), names.insert(name).inserted,
        parent(record.path).utf8.elementsEqual(parent(text.path).utf8),
        let proposed = record.documentDestination,
        proposed.utf8.elementsEqual(parent(target).appendingRemote(name).utf8),
        let content = record.sealedUpload, content.count == 32,
        name == "TXT.rtf" || !record.state.hasPrefix(Self.prefix)
      else { throw Self.invalid }
      ids.append(id)
      digest.update(data: Data((id + "\0" + record.path + "\0").utf8))
      digest.update(data: content)
    }
    identifiers = ids
    state = Self.prefix + lowerHex(digest.finalize()) + "/" + ids.joined(separator: ",")
  }
}

extension PendingUpload {
  package var packageDestination: String? {
    guard FinderPackageReceipt(self) != nil, let proposed = documentDestination else { return nil }
    return parent(proposed)
  }
}
