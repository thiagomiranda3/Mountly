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
    private func readTagged(
      _ kind: Provider, into output: URL, expected: [TaggedDocument: Set<String>],
      round: Int
    ) async throws {
      let fm = FileManager.default
      try fm.createDirectory(at: output, withIntermediateDirectories: false)
      let reader = try profile(kind, hidden: true, writable: false)
      let label = kind.rawValue + " #" + String(round)
      let prior = Set(try AttributeFixture.samples(forkSize: taggedFork).map(\.0))
      try await mounted(reader) { point, _ in
        func copy(_ op: TaggedDocument, from source: URL, previous: Bool) throws {
          let name = (previous ? "Previous-" : "") + op.rawValue
          let dest = output.appending(path: name)
          try fm.copyItem(at: source, to: dest)
          let required = previous ? prior : expected[op]
          let actual = try op.attributes(dest, on: label + " " + name)
          if actual != required {
            // Inspect the original only after the unassisted copy. Keep
            // the first failure visible even if a later read succeeds.
            let observed = try? op.attributes(source, on: label + " on volume")
            print(
              "ATTRIBUTE MISMATCH", label, name, source.lastPathComponent,
              "local", actual.sorted(), "mounted", observed?.sorted() ?? ["unreadable"])
            Issue.record("Attribute mismatch: \(label) \(name) from \(source.lastPathComponent)")
          }
        }
        for op in TaggedDocument.allCases {
          try copy(op, from: point.appending(path: op.rawValue), previous: false)
        }
        // Open the regular document through WebDAVFS. Never copy ._ manually.
        let backups = try fm.contentsOfDirectory(at: point, includingPropertiesForKeys: nil)
          .filter { $0.lastPathComponent.hasPrefix("Mountly-backup-") }
        for file in backups {
          let content = try Data(contentsOf: file)
          for op in [TaggedDocument.atomic, .editor] where content == op.original {
            try copy(op, from: file, previous: true)
          }
        }
      }
      for op in [TaggedDocument.atomic, .editor] {
        let previous = output.appending(path: "Previous-" + op.rawValue)
        #expect(try Data(contentsOf: previous) == op.original)
        #expect(try op.attributes(previous, on: label + " previous") == prior)
      }
      for op in TaggedDocument.allCases {
        let dest = output.appending(path: op.rawValue)
        #expect(try Data(contentsOf: dest) == op.edit)
        let actual = try op.attributes(dest, on: label)
        let required = try #require(expected[op])
        #expect(actual == required)
      }
      print("TAGGED READ", label)
    }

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
      let env = ProcessInfo.processInfo.environment
      let paired = env["MOUNTLY_FINDER_TAGGED_PAIR"] == "1"
      let readers = paired ? 2 : 1
      let reads = env["MOUNTLY_FINDER_TAGGED_READS"] ?? String(readers)
      let rounds = try #require(Int(reads))
      try #require(rounds >= readers && rounds < Int.max)
      for kind in fixtureProviders {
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
        let expected = local
        for first in stride(from: 1, through: rounds, by: readers) {
          await withTaskGroup(of: Void.self) { group in
            for round in first...min(rounds, first + (readers - 1)) {
              let suffix = round == 1 ? "" : "-\(round)"
              let output = root.appending(
                path: "Mac-" + kind.rawValue + suffix, directoryHint: .isDirectory)
              group.addTask {
                do {
                  try await readTagged(kind, into: output, expected: expected, round: round)
                } catch {
                  Issue.record(error, "After remount of \(kind.rawValue) round \(round)")
                }
              }
            }
          }
        }
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
      }
    }
  }
#endif
