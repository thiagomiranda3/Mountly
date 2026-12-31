#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  private struct FolderLab {
    let api: DropboxAPI
    let base: URL

    init() throws {
      let env = ProcessInfo.processInfo.environment
      api = .loopback(try #require(env["MOUNTLY_DROPBOX_FOLDERS"].flatMap(UInt16.init)))
      base = URL(
        fileURLWithPath: try #require(env["MOUNTLY_DROPBOX_FOLDER_ROOT"]), isDirectory: true
      )
      .resolvingSymlinksInPath()
    }

    func account(_ mode: String, id: UUID = UUID()) throws -> Account {
      var current = try newCopyAccount(api, id: id)
      current.profile.root = "Espaço \(mode)/Férias"
      return current
    }

    func permit(_ mode: String, using account: Account) async throws -> DropboxCopyPermit {
      let request = try await DropboxLogin.prepareCopy(for: account)
      let url = try #require(
        URLComponents(url: request.authorizationURL, resolvingAgainstBaseURL: false))
      let challenge = try #require(url.queryItems?.first { $0.name == "code_challenge" }?.value)
      let permit = try await request.approveCopy(mode + "|" + challenge, for: account)
      try #require(permit.folderID == "id:Folder-" + mode)
      try #require(permit.folderPath == "/" + account.profile.root)
      return permit
    }

    func name(_ mode: String) -> String { "Relatório \(mode) 😀.bin" }
    func records(_ mode: String) -> URL { base.appendingPathComponent(mode) }

    func send(_ mode: String, source: CloudCopySource, shared: Bool = false)
      async throws -> DropboxCopyPermit.Outcome
    {
      let current = try account(mode)
      let permit = try await permit(mode, using: current)
      try #require(permit.shared == (mode == "shared" || mode == "denied"))
      let review = try permit.review(source, as: name(mode), for: current)
      try #require(review.folderPath == permit.folderPath && review.name == name(mode))
      let outcome = try await permit.send(
        source, as: name(mode), for: current, recordingAt: records(mode),
        confirmingSharedFolder: shared
      ) { _ in }
      try #require(
        try await CloudCopyRecord.count(for: current.profile.id, base: records(mode))
          == (outcome == .uncertain ? 1 : 0))
      if outcome == .uncertain {
        let archive = try await BatchReceipts.archive(base: records(mode))
        let group = try #require(archive.folders.first)
        let entry = try #require(try await group.history().records.first)
        let file = base.appendingPathComponent(mode.hasPrefix("part") ? "large" : "small")
        try #require(
          try await CloudCopyRecord.compareLocal(
            entry, in: group, file: file, excluding: [], base: records(mode)))
      }
      print("Dropbox subfolder", mode, outcome)
      return outcome
    }

    func check(_ mode: String) async throws -> DropboxCopyReview.Result {
      let folder = records(mode)
      let archive = try await BatchReceipts.archive(base: folder)
      let group = try #require(archive.folders.first)
      let entry = try #require(try await group.history().records.first)
      let current = try account(mode, id: group.id)
      let record = try await CloudCopyRecord.open(entry, for: current, base: folder)
      try #require(record.name == name(mode) && record.folderName == "/" + current.profile.root)
      let review = try await record.dropboxCheck(for: current)
      return try await review.compare(for: current)
    }
  }
#endif

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FOLDERS"] != nil))
  func dropboxFolderWrites() async throws {
    let lab = try FolderLab()
    let source = try await CloudCopySource.select(
      lab.base.appendingPathComponent("small"), for: .dropbox)
    let large = try await CloudCopySource.select(
      lab.base.appendingPathComponent("large"), for: .dropbox)
    for mode in ["missing", "readonly", "malformed", "removed"] {
      await #expect(throws: Failure.self) {
        try await DropboxLogin.prepareCopy(for: lab.account(mode))
      }
    }
    for mode in ["browser", "unshared"] {
      await #expect(throws: Failure.self) { try await lab.permit(mode, using: lab.account(mode)) }
    }
    for mode in ["denied", "swapped", "sharing", "gone", "occupied", "partswap"] {
      await #expect(throws: Failure.self) {
        try await lab.send(mode, source: mode == "partswap" ? large : source)
      }
    }
    for mode in ["ordinary", "shared", "parts", "lost"] {
      let result = try await lab.send(
        mode, source: mode == "parts" ? large : source, shared: mode == "shared")
      try #require(result == (mode == "lost" ? .matchingWithoutReceipt : .created))
    }
    for mode in ["moved", "late", "partmoved"] {
      let result = try await lab.send(mode, source: mode == "partmoved" ? large : source)
      try #require(result == .uncertain)
    }
    for mode in ["ordinary", "absent", "readswap"] {
      let current = try lab.account(mode)
      let review = try await DropboxCopyReview.prepare(source, as: lab.name(mode), for: current)
      if mode == "readswap" {
        await #expect(throws: Failure.self) {
          try await review.compare(for: current, checking: source)
        }
      } else {
        let result = try await review.compare(for: current, checking: source)
        try #require(result == (mode == "absent" ? .missing : .matches))
      }
    }
    try source.confirmSelection()
    try large.confirmSelection()
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FOLDERS"] != nil))
  func dropboxFolderRecover() async throws {
    let lab = try FolderLab()
    let restored = ProcessInfo.processInfo.environment["MOUNTLY_FOLDER_RESTORED"] == "1"
    for mode in ["moved", "late", "partmoved"] {
      if restored {
        try #require(try await lab.check(mode) == .matches)
      } else {
        await #expect(throws: Failure.self) { try await lab.check(mode) }
      }
    }
  }
#endif
