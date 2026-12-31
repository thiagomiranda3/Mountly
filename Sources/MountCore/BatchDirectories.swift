import Foundation

/// A single batch always stays on one connection. A second directory
/// is allowed only for copies, and must be an exact, distinct spelling.
struct BatchDirectories: Sendable {
  let source: String
  let copyTo: String?
  var destination: String { copyTo ?? source }

  init(_ source: String, copyTo: String? = nil) throws {
    try BatchNameFolder.requirePath(source)
    if let copyTo {
      try BatchNameFolder.requirePath(copyTo)
      guard !source.utf8.elementsEqual(copyTo.utf8) else { throw BatchNameFolder.unavailable }
      for (a, b) in zip(source.remoteParts, copyTo.remoteParts) {
        if a.utf8.elementsEqual(b.utf8) { continue }
        guard BatchNameFolder.key(a) != BatchNameFolder.key(b) else {
          throw BatchNameFolder.changed
        }
        break
      }
    }
    self.source = source
    self.copyTo = copyTo
  }

  // Keep old receipts readable. A reader that knows only one folder
  // must reject this target rather than resuming in the source folder.
  func target(_ profile: Profile) -> String {
    guard let copyTo else { return profile.recoveryTarget(source) }
    return profile.recoveryTarget(source + "\0copy-to\0" + copyTo)
  }

  struct Listings: Sendable {
    let source: [Entry]
    // nil means a single listing covered both names. An empty destination
    // is different: it can accept a copy with the exact same name.
    let separate: (path: String, entries: [Entry])?
  }

  /// Walk the common ancestors once per check, including for a source
  /// or destination at the volume root. Never cache across mutations.
  func read(
    check: () throws -> Void, list: (String) throws -> [Entry]
  ) throws -> Listings {
    func requireDirectory(_ component: String, in entries: [Entry]) throws {
      let key = BatchNameFolder.key(component)
      var found = false
      for (i, item) in entries.enumerated() {
        if i.isMultiple(of: 512) { try check() }
        guard BatchNameFolder.key(item.name) == key else { continue }
        guard !found, item.directory, item.name.utf8.elementsEqual(component.utf8) else {
          throw BatchNameFolder.changed
        }
        found = true
      }
      guard found else { throw BatchNameFolder.changed }
    }

    func descend(
      from parent: String, entries: [Entry], through components: ArraySlice<String>
    ) throws -> [Entry] {
      var path = parent
      var current = entries
      for part in components {
        try requireDirectory(part, in: current)
        try check()
        path = path.appendingRemote(part)
        current = try list(path)
      }
      return current
    }

    let left = source.remoteParts
    let right = copyTo?.remoteParts ?? left
    var common = ""
    var count = 0
    for (a, b) in zip(left, right) {
      guard a.utf8.elementsEqual(b.utf8) else { break }
      try check()
      try requireDirectory(a, in: list(common))
      common = common.appendingRemote(a)
      count += 1
    }
    try check()
    let shared = try list(common)
    let first = try descend(from: common, entries: shared, through: left.dropFirst(count))
    let second = try copyTo.map { path in
      (path, try descend(from: common, entries: shared, through: right.dropFirst(count)))
    }
    try check()
    return Listings(source: first, separate: second)
  }
}
