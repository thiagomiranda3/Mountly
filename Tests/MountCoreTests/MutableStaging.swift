import Foundation
import Testing

@testable import MountCore

#if DEBUG
  // A separate connection in the original run was finishing a bounded
  // range while the client checked the outcome of the refused replacement.
  @concurrent private func unrelatedFTPRange(_ parent: Profile) async throws {
    var p = parent
    p.root = ""
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    let client = Remote(Account(p, secret: "test-only"))
    let item = Entry(name: "Ação 1.txt", size: 16)
    let bytes = try client.read(item.name, entry: item, at: 5, count: 4)
    #expect(bytes == Data("5678".utf8))
  }

  /// A second program need not respect our lock or our UUIDs. Check the remote
  /// bytes independently of Mountly's caches and preserve the local journal.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
  func integrityServerChangesDuringStaging() async throws {
    enum Event: String, CaseIterable {
      case early, create, replace, append, empty, backupChanged, priorMoved, noReceipt, placeholder,
        reset
    }
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    var rounds: Int?
    if let requested = env["MOUNTLY_FTP_REUSE_ROUNDS"] {
      let count = try #require(Int(requested))
      try #require((1...500).contains(count))
      rounds = count
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let before = Data("baseline".utf8)
    let original = root.appendingPathComponent("before")
    try before.write(to: original)
    for (kind, port) in zip(fixtureProviders, ports) where kind.usesRename || kind == .dav {
      if rounds != nil && !kind.usesFTP { continue }
      var p = Profile()
      p.kind = kind
      p.name = "Mutable stage"
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      p.root = "External-" + kind.rawValue
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let parent = p
      let events = rounds.map { Array(repeating: Event.backupChanged, count: $0) } ?? Event.allCases
      for (index, event) in events.enumerated() {
        let group = rounds == nil ? "Integrity-Mutable" : "Integrity-Mutable-\(index)"
        if index == 0 || rounds != nil {
          try Remote(Account(parent, secret: "test-only")).mkdir(group)
        }
        p.root = parent.root.appendingRemote(group)
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        let account = Account(p, secret: "test-only")
        if event == .early && !kind.usesRename { continue }
        let path = event.rawValue + ".txt"
        // A lost verification reply must fail this test with enough context
        // to reproduce it. Do not reconnect or retry the original write.
        func inspect<T>(_ operation: String, _ action: () throws -> T) throws -> T {
          do { return try action() } catch {
            print("Staging check failed", kind, event, index, operation)
            throw error
          }
        }
        let replace = [
          Event.replace, .backupChanged, .priorMoved, .noReceipt, .placeholder, .reset,
        ].contains(
          event)
        let mine =
          event == .early
          ? Data("damage-in-transit".utf8)
          : event == .empty ? Data() : Data("my-edit!".utf8)
        let other =
          event == .early
          ? Data("Damage-in-transit".utf8)
          : event == .append ? mine + Data("more".utf8) : Data("external".utf8)
        let outside = root.appendingPathComponent("other")
        try other.write(to: outside)
        let direct = Remote(account)
        if event == .placeholder {
          let empty = root.appendingPathComponent("empty")
          try Data().write(to: empty)
          try direct.call(p.url(path), upload: empty)
        } else if replace {
          try direct.call(p.url(path), upload: original)
        }
        let client = try Storage(account)
        let prior: Entry?
        do {
          prior = replace ? try await client.stat(path) : nil
        } catch {
          print("Staging check failed", kind, event, index, "initial lookup")
          throw error
        }
        let journal = try Journal(
          profile: p, path: path, size: Int64(mine.count), version: prior?.etag ?? "", base: root)
        try mine.write(to: journal.file)
        let proof = try fileDigest(journal.file)
        try journal.beginUpload(proof)
        let folder = journal.folder
        if event == .placeholder {
          try await client.apply(
            .put(journal.file, prior), to: path, expected: proof, journal: journal)
          let reference = try #require(try PendingUpload(folder: folder).locations?.backup)
          let entries = try inspect("list after publication") { try direct.list("") }
          #expect(entries.contains { $0.name == reference && !$0.directory && $0.size == 0 })
          #expect(entries.contains { $0.name == path && $0.size == Int64(mine.count) })
          continue
        }
        if event == .noReceipt {
          try await client.observeWriteStages { marker in
            guard marker == "staged" else { return }
            do {
              try Data("occupied".utf8).write(
                to: PreviousReceipt.location(folder), options: .withoutOverwriting)
            } catch { Issue.record(error) }
          }
        } else if event == .priorMoved {
          try await client.observeWriteStages { marker in
            guard marker == "moving" else { return }
            do {
              // An outside client moved the original before our first MOVE.
              // Even identical bytes at the expected backup name cannot prove
              // that this transaction issued a command.
              guard let prior, let name = try PendingUpload(folder: folder).locations?.backup else {
                throw Failure("Missing backup")
              }
              try Remote(account).move(path, name, entry: prior)
            } catch { Issue.record(error) }
          }
        } else if event != .early {
          try await client.interceptPublication { [weak client] target in
            guard target == path, let locations = try PendingUpload(folder: folder).locations else {
              throw Failure("Missing transaction")
            }
            if event == .reset {
              client?.resetSession()
            } else if event == .backupChanged {
              guard let backup = locations.backup else { throw Failure("Missing backup path") }
              try Remote(account).call(account.profile.url(backup), upload: outside)
            } else {
              try Remote(account).call(account.profile.url(locations.temporary), upload: outside)
            }
          }
        }
        do {
          try await client.apply(
            .put(journal.file, prior), to: path, expected: proof, journal: journal)
          Issue.record("Published a changed temporary file on \(kind) \(event)")
        } catch {
          try journal.record("unconfirmed")
          if event == .noReceipt && !fm.fileExists(atPath: PreviousReceipt.location(folder).path) {
            print(
              "Staging check failed", kind, event, index, "before receipt blocker",
              error.localizedDescription)
            throw error
          }
        }
        let pending = try PendingUpload(folder: folder)
        #expect(try pending.hasVerifiedPayload())
        let names = try #require(pending.locations)
        let entries: [Entry]
        if rounds != nil || (kind.usesFTP && event == .noReceipt) {
          // Keep a real unrelated range in flight during inspection,
          // independent of the order or number of other test processes.
          async let otherRead: Void = unrelatedFTPRange(parent)
          entries = try inspect("list after refusal") { try direct.list("") }
          try await otherRead
        } else {
          entries = try inspect("list after refusal") { try direct.list("") }
        }
        func bytes(_ name: String?) throws -> Data? {
          guard let name, let file = entries.first(where: { $0.name == name }) else { return nil }
          if file.size == 0 { return Data() }
          return try direct.read(name, entry: file, at: 0, count: Int(file.size))
        }
        let temporary = try inspect("read stage") { try bytes(names.temporary) }
        let target = try inspect("read destination") { try bytes(path) }
        let backup = try inspect("read previous") { try bytes(names.backup) }
        let expected =
          [.reset, .backupChanged, .priorMoved, .noReceipt].contains(event) ? mine : other
        #expect(temporary == expected, "stage \(kind) \(event)")
        if event == .reset {
          #expect(target == nil && backup == before, "session \(kind)")
          if let claim = names.reservation {
            #expect(entries.contains { $0.name == claim && $0.directory })
          }
          try await exercisePreviousVersion(
            pending, account: account, expected: before, root: root)
        } else if event == .noReceipt {
          #expect(!pending.canSavePrevious(using: p))
          #expect(try Data(contentsOf: PreviousReceipt.location(folder)) == Data("occupied".utf8))
          #expect(target == before && backup == nil, "failed to seal the prior proof")
        } else if event == .priorMoved {
          #expect(target == nil && backup == before, "moved before command")
        } else if event == .backupChanged {
          #expect(target == nil && backup == other, "changed backup \(kind)")
        } else if replace {
          #expect(target == before || (target == nil && backup == before), "previous \(kind)")
        } else {
          #expect(target == nil, "destination \(kind) \(event)")
        }
      }
      print("Checked staged file identity", kind, events.count)
    }
  }
#endif
