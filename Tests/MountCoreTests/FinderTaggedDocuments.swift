#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  // Exercise the streaming witness. Smaller raw samples exercise
  // the single-read path, including same-size replacements.
  private let taggedFork = 262_145

  private enum TaggedDocument: String, CaseIterable {
    case direct = "Direto.txt"
    case atomic = "Atômico.txt"
    case editor = "Relatório #1.txt"

    var original: Data { Data(("Original " + rawValue + "\n").utf8) }
    var edit: Data { Data(("Edited " + rawValue + "\n").utf8) }

    func save(_ target: URL) async throws {
      try #require(try Data(contentsOf: target) == original)
      switch self {
      case .direct: try edit.write(to: target)
      case .atomic: try edit.write(to: target, options: .atomic)
      case .editor:
        try await TestTextDocument.save(target, to: target, before: original, after: edit)
      }
      try #require(try Data(contentsOf: target) == edit)
    }

    func attributes(_ target: URL, on label: String) throws -> Set<String> {
      var result = Set<String>()
      for (key, bytes) in try AttributeFixture.samples(forkSize: taggedFork) {
        var data = Data(count: bytes.count)
        let size = data.withUnsafeMutableBytes {
          getxattr(target.path, key, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        if size == -1 && errno == ENOATTR { continue }
        try #require(size == bytes.count && data == bytes, "Unexpected \(key) on \(target)")
        result.insert(key)
      }
      print("SAVED ATTRIBUTES", label, rawValue, result.sorted())
      return result
    }
  }

  extension FinderRoundTrip {
    /// Compare the editor's own attribute policy on the Mac with its
    /// output after closing, ejecting, reopening and copying from WebDAVFS.
    func exerciseTaggedDocuments() async throws {
      let fm = FileManager.default
      let originals = root.appending(path: "InputTags", directoryHint: .isDirectory)
      let control = root.appending(path: "ControlTags", directoryHint: .isDirectory)
      try fm.createDirectory(at: originals, withIntermediateDirectories: false)
      try fm.createDirectory(at: control, withIntermediateDirectories: false)
      var local = [TaggedDocument: Set<String>]()
      for op in TaggedDocument.allCases {
        let file = originals.appending(path: op.rawValue)
        let dest = control.appending(path: op.rawValue)
        try op.original.write(to: file, options: .withoutOverwriting)
        try AttributeFixture.attach(file, forkSize: taggedFork)
        try fm.copyItem(at: file, to: dest)
        try AttributeFixture.verify(dest, forkSize: taggedFork)
        try await op.save(dest)
        local[op] = try op.attributes(dest, on: "Mac")
      }
      for kind in fixtureProviders {
        let output = root.appending(path: "Mac-" + kind.rawValue, directoryHint: .isDirectory)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let p = try profile(kind, hidden: true, writable: true)
        try await mounted(p) { point, _ in
          for op in TaggedDocument.allCases {
            try fm.copyItem(
              at: originals.appending(path: op.rawValue), to: point.appending(path: op.rawValue))
          }
        }
        try await mounted(p) { point, _ in
          for op in TaggedDocument.allCases {
            do {
              let target = point.appending(path: op.rawValue)
              try await op.save(target)
              print("EDIT TAGGED", kind.rawValue, op.rawValue)
            } catch {
              Issue.record(error, "Editing \(op.rawValue) on \(kind.rawValue)")
            }
          }
        }
        let reader = try profile(kind, hidden: true, writable: false)
        try await mounted(reader) { point, _ in
          for op in TaggedDocument.allCases {
            let dest = output.appending(path: op.rawValue)
            try fm.copyItem(at: point.appending(path: op.rawValue), to: dest)
          }
          // Open through the regular Finder representation, not a raw
          // AppleDouble read. The prior version must be a complete file.
          let backups = try fm.contentsOfDirectory(at: point, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Mountly-backup-") }
          for file in backups {
            let content = try Data(contentsOf: file)
            for op in [TaggedDocument.atomic, .editor] where content == op.original {
              let dest = output.appending(path: "Previous-" + op.rawValue)
              try fm.copyItem(at: file, to: dest)
            }
          }
        }
        for op in [TaggedDocument.atomic, .editor] {
          let previous = output.appending(path: "Previous-" + op.rawValue)
          try #require(try Data(contentsOf: previous) == op.original)
          try AttributeFixture.verify(previous, forkSize: taggedFork)
        }
        for op in TaggedDocument.allCases {
          let dest = output.appending(path: op.rawValue)
          do {
            #expect(try Data(contentsOf: dest) == op.edit)
            let actual = try op.attributes(dest, on: kind.rawValue)
            let required = try #require(local[op])
            #expect(actual == required)
          } catch {
            Issue.record(error, "After remount of \(kind.rawValue) \(op.rawValue)")
          }
        }
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
      }
    }
  }
#endif
