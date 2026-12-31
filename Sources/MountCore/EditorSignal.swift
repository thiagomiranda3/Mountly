import Foundation

/// Advisory only. Never open, remove or take ownership of a marker. An
/// abbreviated owner name can refer to multiple documents in the folder.
struct EditorSignal: LocalizedError {
  let path: String
  let candidates: [String]

  init?(_ path: String, profile: Profile, reviewingBatch: Bool = false) {
    guard profile.writableDisk || (reviewingBatch && profile.batchNameOperation != nil),
      let name = path.remoteName,
      !name.hasPrefix("~$"), !name.hasPrefix(".~lock.")
    else { return nil }
    self.path = path
    var names = [".~lock." + name + "#"]
    let ext = (name as NSString).pathExtension.lowercased()
    switch ext {
    case "doc", "docx", "docm", "dot", "dotx", "dotm", "rtf", "odt":
      let stem = (name as NSString).deletingPathExtension
      let units = stem.utf16.count
      let skip = units >= 8 ? 2 : (units == 7 ? 1 : 0)
      if skip > 0 {
        let suffix = name.utf16.dropFirst(skip)
        // Do not invent a replacement character for a split surrogate pair.
        if let first = suffix.first, !(0xDC00...0xDFFF).contains(first) {
          names.append("~$" + String(decoding: suffix, as: UTF16.self))
        }
      }
      fallthrough
    case "xlsx", "xlsm", "xlsb", "ods", "ppt", "pptx", "pptm", "odp":
      names.append("~$" + name)
    default: break
    }
    candidates = names
  }

  var errorDescription: String? { conflict.message }

  var conflict: Failure {
    Failure(
      L("Possível edição em outro dispositivo · ") + path + "\n"
        + L(
          "Há um marcador de edição na pasta remota. Ele pode ser antigo ou pertencer a outro documento. Confira com quem está editando ou salve uma cópia com outro nome."
        ),
      412)
  }

  /// The writer already needed an authoritative parent listing. Never add
  /// per-file probes to Finder reads or use a cached negative as permission.
  func check(_ folder: DirectoryCache.Listing?) throws {
    guard let folder else { throw Failure(L("O destino mudou durante o envio."), 412) }
    for name in candidates {
      if let i = folder.index[name], !folder.entries[i].directory { throw self }
    }
  }

  func present(in entries: [Entry]) -> Bool {
    entries.contains {
      !$0.directory && ($0.name.hasPrefix("~$") || $0.name.hasPrefix(".~lock."))
        && candidates.contains($0.name)
    }
  }
}
