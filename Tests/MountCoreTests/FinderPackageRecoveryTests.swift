#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  private struct RecoveryGroup {
    let members: [String: PendingUpload]
    let text: PendingUpload

    init(_ base: URL, _ files: [String: Data], profile: Profile = Profile()) throws {
      let root = base.appending(path: "Pending")
      var logs = [String: Journal]()
      var records = [PendingUpload]()
      for (name, data) in files {
        let path = "(A Document Being Saved By Test)/Report.rtfd/" + name
        let log = try Journal(
          profile: profile, path: path, size: Int64(data.count), version: "", base: root)
        let writer = try JournalWriter(log)
        try writer.write(contentsOf: data)
        try writer.finish()
        let content = try log.files.verifiedDigest(log.file)
        try log.beginUpload(content)
        try log.awaitDocument("Report.rtfd/" + name, digest: content)
        logs[name] = log
        records.append(try PendingUpload(folder: log.folder))
      }
      let main = try #require(logs["TXT.rtf"])
      try main.recordPackage(FinderPackageReceipt(members: records))
      members = try logs.mapValues { try PendingUpload(folder: $0.folder) }
      text = try PendingUpload(folder: main.folder)
      try #require(text.packageDestination == "Report.rtfd")
      #expect(!text.canRecover)
      #expect(text.documentDestination == "Report.rtfd/TXT.rtf")
      #expect(members.values.count { $0.packageDestination != nil } == 1)
    }
  }

  private func sandbox() throws -> URL {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  @Test @MainActor func finderPackageRecoveryReopensTwoIndependentAttempts() async throws {
    let root = try sandbox()
    defer { try? FileManager.default.removeItem(at: root) }
    let selection = try await LocalCopyFolder.inspect(root)
    let profile = Profile()
    let versions = try [1, 2].map { try TestPackage.make($0, in: root) }
    let groups = try versions.map { try RecoveryGroup(root, $0.files, profile: profile) }
    for (index, group) in groups.enumerated() {
      let target = root.appending(path: "Restored \(index).rtfd", directoryHint: .isDirectory)
      try await RecoveryIO.perform(for: profile.id) {
        try group.text.exportPackage(to: target, in: selection)
      }
      try versions[index].require(target, revision: index + 1)
      #expect(throws: Failure.self) { try group.text.exportPackage(to: target, in: selection) }
      try versions[index].require(target, revision: index + 1)
      for item in group.members.values {
        #expect(try PendingUpload(folder: item.id) == item)
      }
    }
  }

  @Test func finderPackageRecoveryRefusesMissingLockedAndModifiedMembers() async throws {
    let root = try sandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let folder = try await LocalCopyFolder.inspect(root)
    let target = root.appending(path: "Recovered.rtfd")
    let bytes = Data("exact bytes".utf8)
    let files = ["TXT.rtf": Data("text".utf8), "data": bytes, "empty": Data()]
    let group = try RecoveryGroup(root, files)
    let other = try #require(group.members["data"])
    #expect(throws: Failure.self) {
      try group.text.exportPackage(to: root.appending(path: "Recovered.app"), in: folder)
    }
    #expect(throws: Failure.self) { try other.exportPackage(to: target, in: folder) }
    let lease = try Journal.lease(other.id)
    #expect(throws: Failure.self) { try group.text.exportPackage(to: target, in: folder) }
    lease.finish()
    let moved = root.appending(path: "other")
    try fm.moveItem(at: other.id, to: moved)
    #expect(throws: Failure.self) { try group.text.exportPackage(to: target, in: folder) }
    try fm.createSymbolicLink(at: other.id, withDestinationURL: moved)
    #expect(throws: Failure.self) { try group.text.exportPackage(to: target, in: folder) }
    try fm.removeItem(at: other.id)
    try fm.moveItem(at: moved, to: other.id)
    try Data("other bytes".utf8).write(to: other.file)
    #expect(throws: Failure.self) { try group.text.exportPackage(to: target, in: folder) }
    #expect(!fm.fileExists(atPath: target.path))
    #expect(try fm.contentsOfDirectory(atPath: root.path) == ["Pending"])
    try bytes.write(to: other.file)
    try group.text.exportPackage(to: target, in: folder)
    for (name, data) in files {
      #expect(try Data(contentsOf: target.appending(path: name)) == data)
    }
  }

  @Test func finderPackageRecoveryNeverAdoptsALateArrival() async throws {
    let root = try sandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let folder = try await LocalCopyFolder.inspect(root)
    let source = ["TXT.rtf": Data("Text".utf8), "Note.txt": Data("Note".utf8)]
    let group = try RecoveryGroup(root, source)
    for actor in ["target", "inside", "source"] {
      let target = root.appending(path: "\(actor).rtfd", directoryHint: .isDirectory)
      let touched = Mutex<URL?>(nil)
      let foreign = Data("Third party data".utf8)
      let attachment = try #require(group.members["Note.txt"])
      let hook: @Sendable (ExportFile.Point, URL) throws -> Void = { point, path in
        guard case .published = point else { return }
        try touched.withLock { occupied in
          guard occupied == nil else { return }
          let peer: URL
          switch actor {
          case "target":
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            peer = target.appending(path: "Third.txt")
          case "inside": peer = path.deletingLastPathComponent().appending(path: "Third.txt")
          default:
            occupied = attachment.file
            try foreign.write(to: attachment.file, options: .atomic)
            return
          }
          try foreign.write(to: peer, options: .withoutOverwriting)
          occupied = peer
        }
      }
      ExportFile.$intercept.withValue(hook) {
        #expect(throws: Failure.self) { try group.text.exportPackage(to: target, in: folder) }
      }
      let peer = try #require(touched.withLock { $0 })
      #expect(try Data(contentsOf: peer) == foreign)
      if actor == "target" {
        #expect(try fm.contentsOfDirectory(atPath: target.path) == ["Third.txt"])
      } else {
        #expect(!fm.fileExists(atPath: target.path))
      }
      #expect(try PendingUpload(folder: group.text.id) == group.text)
    }
  }

  @Test func finderPackageRecoveryIsIndependentOfPendingPagination() async throws {
    let root = try sandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let folder = try await LocalCopyFolder.inspect(root)
    let target = root.appending(path: "Revisão 📎.rtfd")
    var files = ["TXT.rtf": Data("Text".utf8)]
    for index in 1..<FinderPackageSave.limit {
      files["Anexo \(index) · café"] = Data(repeating: UInt8(index), count: index)
    }
    let group = try RecoveryGroup(root, files)
    let receipt = try #require(FinderPackageReceipt(group.text))
    #expect(receipt.identifiers.count == FinderPackageSave.limit)
    try group.text.exportPackage(to: target, in: folder)
    #expect(try fm.contentsOfDirectory(atPath: target.path).count == files.count)
    for (name, data) in files {
      #expect(try Data(contentsOf: target.appending(path: name)) == data)
    }
  }
#endif
