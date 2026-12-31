#if DEBUG
  import AppKit
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  /// No window, recent-document registration or global clipboard.
  private final class TestTextDocument: NSDocument {
    nonisolated let snapshot = Mutex(Data())
    nonisolated override func read(from data: Data, ofType typeName: String) throws {
      snapshot.withLock { $0 = data }
    }
    nonisolated override func data(ofType typeName: String) throws -> Data {
      snapshot.withLock { $0 }
    }

    @MainActor static func save(_ source: URL, to target: URL, before: Data, after: Data) throws {
      let type = "public.plain-text"
      let doc = TestTextDocument()
      defer {
        doc.fileURL = nil
        doc.close()
      }
      doc.fileType = type
      try doc.read(from: source, ofType: type)
      try #require(doc.snapshot.withLock { $0 } == before)
      doc.fileURL = source
      doc.snapshot.withLock { $0 = after }
      try doc.writeSafely(
        to: target, ofType: type, for: source == target ? .saveOperation : .saveAsOperation)
    }
  }

  extension FinderRoundTrip {
    func exerciseDocuments() async throws {
      for kind in fixtureProviders {
        var p = try profile(kind, hidden: true, writable: true)
        p.protectFinderDeletes = true
        try await mounted(p) { point, _ in
          let bulk = ProcessInfo.processInfo.environment["MOUNTLY_FINDER_BULK_READ"]
          if bulk == "all" || bulk == kind.rawValue {
            let start = ContinuousClock.now
            let destination = root.appending(path: "Batch-" + kind.rawValue)
            try FileManager.default.copyItem(at: point.appending(path: "Batch"), to: destination)
            let files = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            try #require(files.count == 520)
            print("DOCUMENT PRELOAD", kind.rawValue, files.count, start.duration(to: .now))
          }
          func item(_ name: String) -> URL {
            point.appending(path: name + ".txt", directoryHint: .notDirectory)
          }
          for op in ["Direto", "Novo", "Atômico", "Outro", "Relatório #1"] {
            let target = item(op)
            let source = op == "Outro" ? item("Base") : target
            let before = Data(("Original " + (op == "Outro" ? "Base" : op) + "\n").utf8)
            let after = Data(("Conteúdo de " + op + " · edição nova\n").utf8)
            do {
              switch op {
              case "Direto", "Atômico", "Novo":
                if op != "Novo" { try #require(try Data(contentsOf: source) == before) }
                try after.write(to: target, options: op == "Direto" ? [] : .atomic)
              default:
                try await TestTextDocument.save(source, to: target, before: before, after: after)
              }
              let saved = try Data(contentsOf: target)
              #expect(saved == after)
              print("SAVE", kind.rawValue, op, "reported success", "equal", saved == after)
            } catch {
              let problem = error as NSError
              let cause = problem.userInfo[NSUnderlyingErrorKey] as? NSError
              print("SAVE", kind.rawValue, op, problem.domain, problem.code, cause?.code ?? -1)
              Issue.record("Save \(kind.rawValue) \(op): \(error.localizedDescription)")
            }
            if op == "Outro" { try #require(try Data(contentsOf: source) == before) }
          }
        }
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
      }
    }
  }
#endif

#if DEBUG
  private let conflictingNames = ["Atomic.txt", "Report.txt"]
  private struct DocumentRaceResult {
    var began = Set<String>()
    var replaced = Set<String>()
    var protected = Set<String>()
  }

  extension FinderRoundTrip {
    /// Two writers use independent connections. Change the version after
    /// the editor has sent its temporary but just before the final MOVE.
    /// The old and intervening contents have exactly the same length.
    func exerciseDocumentRace(_ kind: Provider) async throws {
      let p = try profile(kind, hidden: true, writable: true)
      let account = Account(p, secret: "test-only")
      let peer = root.appending(path: "Peer-\(kind.rawValue).txt")
      try Data("peer-value".utf8).write(to: peer, options: .withoutOverwriting)
      try await Self.verifyDocumentRace(p, root: root) { name in
        try Remote(account).call(p.url(name), upload: peer)
      }
    }

    /// Reuse the identical mounted editor and recovery checks with either
    /// the protocol fixture or an independently scheduled Alpine writer.
    static func verifyDocumentRace(
      _ p: Profile, root: URL, replace: @escaping @Sendable (String) throws -> Void
    ) async throws {
      let kind = p.kind
      let version = Data("base-value".utf8)
      let state = Mutex(DocumentRaceResult())
      try await mounted(
        p, root: root,
        observe: { event in
          guard conflictingNames.contains(event.path) else { return }
          switch event.stage {
          case .receiving where !event.provisional:
            if state.withLock({ $0.began.insert(event.path).inserted }) {
              do {
                try replace(event.path)
                _ = state.withLock { $0.replaced.insert(event.path) }
              } catch { Issue.record(error, "Second document writer failed") }
            }
          case .failed:
            #expect(event.localCopyVerified)
            if event.localCopyVerified { _ = state.withLock { $0.protected.insert(event.path) } }
          case .confirmed where !event.provisional:
            Issue.record("An intervening writer must prevent confirmation")
          default: break
          }
        },
        test: { point, _ in
          for name in conflictingNames {
            let target = point.appending(path: name, directoryHint: .notDirectory)
            let edit = Data(("My new edit of " + name + "\n").utf8)
            var failure: Error?
            if name == "Atomic.txt" {
              try #require(try Data(contentsOf: target) == version)
              do { try edit.write(to: target, options: .atomic) } catch { failure = error }
            } else {
              do {
                try await TestTextDocument.save(target, to: target, before: version, after: edit)
              } catch { failure = error }
            }
            let result = state.withLock { $0 }
            print(
              "DOCUMENT CONFLICT", kind.rawValue, name, (failure as NSError?)?.code ?? 0,
              "peer", result.replaced.contains(name), "pending", result.protected.contains(name))
            #expect(failure != nil)
            #expect(result.replaced.contains(name))
            #expect(result.protected.contains(name))
          }
        })
      let jobs = root.appending(path: "journal/" + p.id.uuidString)
      let files = try FileManager.default.contentsOfDirectory(
        at: jobs, includingPropertiesForKeys: nil)
      let pending = try files.map { try PendingUpload(folder: $0) }
      #expect(pending.count == conflictingNames.count)
      for name in conflictingNames {
        let item = try #require(pending.first { $0.documentDestination == name })
        #expect(!item.canRecover && item.moveDestination == nil)
        try #require(item.sealedUpload != nil)
        let rescue = root.appending(path: "Recovered-\(kind.rawValue)-\(name)")
        try #require(try item.export(to: rescue))
        #expect(try Data(contentsOf: rescue) == Data(("My new edit of " + name + "\n").utf8))
      }
    }
  }
#endif

#if DEBUG
  extension FinderRoundTrip {
    /// An editor can clear a real document, save a second time and reopen
    /// it. An intentional empty save must not be treated as an unused
    /// reservation or as permission to discard a previous version.
    func exerciseEmptyDocuments() async throws {
      for kind in fixtureProviders {
        var p = try profile(kind, hidden: true, writable: true)
        p.protectFinderDeletes = true
        try await mounted(p) { point, _ in
          for name in ["Direct.txt", "Atomic.txt", "AppKit.txt", "New.txt", "Blank.txt"] {
            let item = point.appending(path: name, directoryHint: .notDirectory)
            let source = name == "Blank.txt" ? point.appending(path: "Source.txt") : item
            let before = Data(("Initial " + source.lastPathComponent + "\n").utf8)
            do {
              if name != "New.txt" { try #require(try Data(contentsOf: source) == before) }
              switch name {
              case "Direct.txt": try Data().write(to: item)
              case "AppKit.txt", "Blank.txt":
                try await TestTextDocument.save(source, to: item, before: before, after: Data())
              default: try Data().write(to: item, options: .atomic)
              }
              let saved = try Data(contentsOf: item)
              print("SAVE EMPTY", kind.rawValue, name, "success", saved.count)
              #expect(saved.isEmpty)
              if name == "Blank.txt" { try #require(try Data(contentsOf: source) == before) }
            } catch {
              let problem = error as NSError
              let cause = problem.userInfo[NSUnderlyingErrorKey] as? NSError
              print(
                "SAVE EMPTY", kind.rawValue, name, problem.domain, problem.code, cause?.code ?? -1)
              Issue.record("Save empty \(kind.rawValue) \(name): \(error.localizedDescription)")
            }
          }
        }
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
      }
    }
  }
#endif
