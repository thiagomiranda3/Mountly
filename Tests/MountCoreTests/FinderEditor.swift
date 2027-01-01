#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  extension FinderRoundTrip {
    private static func runEditor(under root: URL, on point: URL, mode: String) async throws {
      // AppKit's document controller, file presenters and read cache
      // are all fresh for each invocation.
      let editor = root.appending(path: "Mountly Editor", directoryHint: .notDirectory)
      try #require(FileManager.default.isExecutableFile(atPath: editor.path))
      let status: Int32 = try await withCheckedThrowingContinuation { continuation in
        let child = Process()
        child.executableURL = editor
        child.arguments = [point.path, mode]
        child.terminationHandler = { process in
          continuation.resume(returning: process.terminationStatus)
        }
        do { try child.run() } catch { continuation.resume(throwing: error) }
      }
      try #require(status == 0, "Editor \(mode)")
    }

    func exerciseEditor() async throws {
      for kind in fixtureProviders {
        for edit in [true, false] {
          let p = try profile(kind, hidden: true, writable: edit)
          let mode = edit ? "edit" : "reopen"
          try await mounted(p) { point, _ in
            try await Self.runEditor(under: root, on: point, mode: mode)
          }
          #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
        }
      }
    }

    private static let edits = [
      "Auto/Report.txt", "Save/Report.txt", "Export/Copy.txt", "SaveAs/Copy.txt",
    ]
    func exerciseEditorRace() async throws {
      let peer = root.appending(path: "Other.txt")
      try Data("peer-value".utf8).write(to: peer, options: .withoutOverwriting)
      for kind in fixtureProviders {
        let p = try profile(kind, hidden: true, writable: true)
        let account = Account(p, secret: "test-only")
        try await Self.verifyEditorRace(p, root: root) { name in
          try Remote(account).call(p.url(name), upload: peer)
        }
      }
    }

    static func verifyEditorRace(
      _ p: Profile, root: URL, replace: @escaping @Sendable (String) throws -> Void
    ) async throws {
      let started = Mutex(Set<String>())
      let saved = Mutex(Set<String>())
      let observe: @Sendable (UploadEvent) -> Void = { event in
        guard edits.contains(event.path), !event.provisional else { return }
        switch event.stage {
        case .receiving:
          if started.withLock({ $0.insert(event.path).inserted }) {
            do { try replace(event.path) } catch {
              Issue.record(error, "Editor conflict writer failed")
            }
          }
        case .failed:
          #expect(event.localCopyVerified)
          if event.localCopyVerified { _ = saved.withLock { $0.insert(event.path) } }
        case .confirmed: Issue.record("Unexpected editor confirmation for \(event.path)")
        default: break
        }
      }
      try await mounted(p, root: root, observe: observe) { point, _ in
        try await runEditor(under: root, on: point, mode: "conflict")
        let jobs = root.appending(path: "journal/" + p.id.uuidString)
        let folders = try FileManager.default.contentsOfDirectory(
          at: jobs, includingPropertiesForKeys: nil)
        let pending = try folders.map { try PendingUpload(folder: $0) }
        #expect(pending.compactMap(\.pairedDocument).sorted() == edits.sorted())
        #expect(pending.compactMap(\.attributesOfDocument).sorted() == edits.sorted())
        let folder = try await LocalCopyFolder.inspect(root)
        for item in pending {
          guard let name = item.pairedDocument else { continue }
          let target = root.appending(
            path: "Together-\(p.kind.rawValue)-\(parent(name))", directoryHint: .isDirectory)
          try await RecoveryIO.perform(for: p.id) {
            try item.exportDocument(to: target, in: folder)
            let output = target.appending(path: try #require(name.remoteName))
            let values = try output.resourceValues(forKeys: [.tagNamesKey])
            let labels = try #require(values.tagNames)
            #expect(Set(labels) == ["Edição " + parent(name), "Café", "Sem cor"])
          }
        }
        print("PASS live editor recovery", p.kind.rawValue, pending.count)
      }
      print(
        "EDITOR RECEIPTS", p.kind.rawValue, started.withLock { $0.sorted() },
        saved.withLock { $0.sorted() })
      #expect(started.withLock { $0 } == Set(edits))
      #expect(saved.withLock { $0 } == Set(edits))
      let jobs = root.appending(path: "journal/" + p.id.uuidString)
      let folders = try FileManager.default.contentsOfDirectory(
        at: jobs, includingPropertiesForKeys: nil)
      let pending = try folders.map { try PendingUpload(folder: $0) }
      // AppKit stages the data and a matching AppleDouble file.
      #expect(pending.count == 2 * edits.count)
      for name in edits {
        guard let item = pending.first(where: { $0.documentDestination == name }) else {
          Issue.record("Missing unconfirmed editor draft \(name)")
          continue
        }
        #expect(!item.canRecover && item.moveDestination == nil && item.sealedUpload != nil)
        let label = parent(name)
        let sidecar = try #require(FinderAtomicCompanion.sidecar(name))
        let metadata = try #require(pending.first { $0.documentDestination == sidecar })
        #expect(
          !metadata.canRecover && metadata.moveDestination == nil && metadata.sealedUpload != nil)
        let file = root.appending(path: "Recovered-\(p.kind.rawValue)-\(label).appledouble")
        try #require(try metadata.export(to: file))
        let data = try Data(contentsOf: file)
        #expect(FinderAtomicCompanion.recognizes(data, size: Int64(data.count)))
        let rescue = root.appending(path: "Recovered-\(p.kind.rawValue)-\(label).txt")
        try #require(try item.export(to: rescue))
        #expect(try Data(contentsOf: rescue) == Data(("from editor " + label + "\n").utf8))
      }
    }
  }
#endif
