import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private enum StageDrop: String, CaseIterable {
    case moved, published, backupList, backupRead, rollbackList, rollbackRead
    case unlock, released, inspect, inspectRead
    case reusedList, reusedStage, reusedBackup, receiptList, receiptStage, receiptBackup

    var externalChange: Bool { self != .moved && self != .published }
    var reuseWriter: Bool {
      switch self {
      case .reusedList, .reusedStage, .reusedBackup, .receiptList, .receiptStage, .receiptBackup:
        true
      default: false
      }
    }
    var dropInspection: Bool { reuseWriter || self == .inspect || self == .inspectRead }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FTP_STAGE_TEST"] == "1"))
  func ftpInterruptedReplacement() async throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let peer = root.appendingPathComponent("peer")
    let external = Data("external".utf8)
    try external.write(to: peer)
    let original = root.appendingPathComponent("original")
    try Data("baseline".utf8).write(to: original)
    let mine = Data("my-edit!".utf8)
    let path = "sample.txt"
    for (kind, port) in zip(fixtureProviders, ports) where kind.usesFTP {
      for event in StageDrop.allCases {
        var p = Profile()
        p.name = "FTP interrupted replacement"
        p.kind = kind
        p.host = "127.0.0.1"
        p.user = "fixture"
        p.allowPlain = true
        p.port = port
        p.readOnly = false
        p.root = "Interruption-\(kind.rawValue)-\(event.rawValue)"
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        let account = Account(p, secret: "test-only")
        let inspector = Remote(account)
        // Match the independent client in integrityServerChangesDuringStaging.
        // Its control connection sits idle across both intervening writers.
        if event.reuseWriter { try inspector.call(p.url(path), upload: original) }
        let client = try Storage(account)
        let previous = try await client.stat(path)
        let journal = try Journal(
          profile: p, path: path, size: Int64(mine.count),
          version: previous.etag, base: root)
        let writer = try JournalWriter(journal)
        try writer.write(contentsOf: mine)
        try writer.finish()
        let proof = try fileDigest(journal.file)
        try journal.beginUpload(proof)
        let folder = journal.folder
        if event.externalChange {
          try await client.interceptPublication { target in
            guard target == path,
              let backup = try PendingUpload(folder: folder).locations?.backup
            else { throw Failure("Missing displaced original") }
            try Remote(account).call(account.profile.url(backup), upload: peer)
          }
        }
        do {
          try await client.apply(
            .put(journal.file, previous), to: path, expected: proof, journal: journal)
          Issue.record("Confirmed an uncertain replacement on \(kind) \(event)")
        } catch let failure as Failure {
          #expect(failure.status == 502, "Unexpected failure on \(kind) \(event)")
          try journal.record("unconfirmed")
        }
        let pending = try PendingUpload(folder: folder)
        #expect(pending.state == "unconfirmed")
        #expect(try pending.hasVerifiedPayload())
        let exported = root.appendingPathComponent(UUID().uuidString)
        #expect(try pending.export(to: exported))
        #expect(try Data(contentsOf: exported) == mine)
        let names = try #require(pending.locations)
        let backup = try #require(names.backup)

        // Interruption while checking the result is not a reason to issue
        // another write. Only a fresh read is allowed in this test.
        if event.dropInspection {
          do {
            let files = try inspector.list("")
            func read(_ name: String) throws -> Data {
              let item = try #require(files.first { $0.name == name })
              return try inspector.read(name, entry: item, at: 0, count: Int(item.size))
            }
            if event.reuseWriter { #expect(try read(names.temporary) == mine) }
            if event.reuseWriter || event == .inspectRead { _ = try read(backup) }
            Issue.record("Inspection accepted a lost response on \(kind) \(event)")
          } catch let failure as Failure {
            #expect(failure.interrupted)
            #expect(failure.status == 502)
            #expect(inspector.handle == nil)
          }
        }

        let direct = Remote(account)
        let entries = try direct.list("")
        func bytes(_ name: String) throws -> Data? {
          guard let item = entries.first(where: { $0.name == name }) else { return nil }
          return try direct.read(name, entry: item, at: 0, count: Int(item.size))
        }
        #expect(try bytes(backup) == (event.externalChange ? external : Data("baseline".utf8)))
        #expect(try bytes(path) == (event == .published ? mine : nil))
        #expect(try bytes(names.temporary) == (event == .published ? nil : mine))
        if let reservation = names.reservation {
          let held = entries.contains { $0.name == reservation && $0.directory }
          #expect(held == (event == .unlock))
        }
        #expect(try Data(contentsOf: journal.file) == mine)
        print("PASS independent FTP inspection", kind, event)
      }
    }
  }
#endif
