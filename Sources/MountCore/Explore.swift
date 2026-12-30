import Foundation

package struct BrowsePage: Sendable {
  package let items: [Entry]
  package let next: String?
}

extension Account {
  package func browser() throws -> Storage {
    var preview = self
    guard !profile.kind.native, profile.kind != .demo else {
      throw Failure(L("Operação indisponível."), 405)
    }
    if preview.profile.name.isEmpty { preview.profile.name = "Mountly" }
    preview.profile.readOnly = true
    return try Storage(preview)
  }

  /// A scoped mount must never inherit the source's journal, shadow, or
  /// unattended write settings. Credentials stay in memory until explicit save.
  package func scoped(to path: String) throws -> Account {
    guard !profile.kind.native, profile.kind != .demo,
      let leaf = try pathParts(path).last
    else { throw Failure(L("Caminho inválido.")) }
    var copy = self
    copy.profile.root = try profile.path(path)
    _ = try pathParts(copy.profile.root)
    copy.profile.id = UUID()
    copy.detachCloudSubfolder()
    copy.profile.catalogRevision = nil
    copy.profile.name = profile.kind == .crypt ? "" : leaf
    copy.profile.auto = false
    copy.profile.wifi = nil
    copy.profile.localDisk = true
    copy.profile.readOnly = true
    copy.profile.localEdits = nil
    copy.profile.autoUpload = nil
    copy.profile.keepDrafts = nil
    copy.profile.recordActivity = nil
    if !validComponent(leaf) || leaf.hasPrefix(".") || leaf.contains(":") || leaf.utf8.count > 100 {
      copy.profile.name = ""
    }
    return copy
  }
}
