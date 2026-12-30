import Foundation

/// Applied to the leaf before counting a match or skipping a page. It never
/// affects traversal, copied bytes or the identity of a selected item.
package struct SearchFilter: Hashable, Sendable {
  package enum Kind: Hashable, Sendable { case all, files, folders }
  package var kind: Kind
  package var fileExtension: String
  package init(_ kind: Kind = .all, fileExtension: String = "") {
    self.kind = kind
    self.fileExtension = fileExtension
  }
  package var active: Bool { kind != .all }
}

/// Compile the suffix once per search. The common ASCII case compares only
/// the tail, without constructing a URL or a lowercased string per name.
struct SearchMatcher {
  private let term: NameFilter
  private let includePath: Bool
  private let kind: SearchFilter.Kind
  private let suffix: String
  private let ascii: [UInt8]

  init(_ text: String, filter: SearchFilter, paths: Bool) {
    term = NameFilter(text)
    includePath = paths && text.utf8.contains(47)
    kind = filter.kind
    let raw = filter.fileExtension.trimmingCharacters(in: .whitespacesAndNewlines)
    if filter.kind == .files && !raw.isEmpty {
      suffix = raw.hasPrefix(".") ? raw : "." + raw
      ascii = suffix.utf8.allSatisfy { $0 < 128 } ? suffix.utf8.map(NameFilter.fold) : []
    } else {
      suffix = ""
      ascii = []
    }
  }

  func matches(_ name: String, directory: Bool, in folder: String = "") -> Bool {
    switch kind {
    case .all: break
    case .files: guard !directory && matchesExtension(name) else { return false }
    case .folders: guard directory else { return false }
    }
    return term.matches(includePath ? "/" + folder.appendingRemote(name) : name)
  }

  private func matchesExtension(_ name: String) -> Bool {
    guard !suffix.isEmpty else { return true }
    guard suffix != "." else { return false }
    if !ascii.isEmpty,
      let result = name.utf8.withContiguousStorageIfAvailable({ bytes -> Bool? in
        guard bytes.count > ascii.count else { return false }
        let start = bytes.count - ascii.count
        for index in ascii.indices.reversed() {
          let byte = bytes[start + index]
          guard byte < 128 else { return nil }
          guard NameFilter.fold(byte) == ascii[index] else { return false }
        }
        return true
      }) ?? nil
    {
      return result
    }
    guard let match = name.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards])
    else { return false }
    return match.lowerBound != name.startIndex
  }
}
