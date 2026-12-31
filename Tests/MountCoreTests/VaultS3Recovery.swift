#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension VaultPeer {
    /// The loopback controller edits the destination after the first GET,
    /// or the staged file between the local hash and the final S3 listing.
    /// The competing writer must survive every failure path.
    func interruptedSave(_ phase: String, plan: S3VaultCheck, store: Storage) async throws {
      let parent = root.appending(path: phase, directoryHint: .isDirectory)
      let target = parent.appending(path: "output", directoryHint: .isDirectory)
      let folder = try await LocalCopyFolder.inspect(parent, freeName: "output")
      let control = DownloadControl()
      do {
        try await plan.save(on: store, to: target, in: folder, control: control) { _, _ in
          if phase == "save-cancel" { control.cancel() }
          if phase == "save-session" { store.resetSession() }
        }
        Issue.record("Unexpected publication in \(phase)")
      } catch let retained as LocalVault.Incomplete {
        try #require(phase == "save-change")
        try #require(retained.folder.deletingLastPathComponent().path == parent.path)
        try #require(retained.folder.lastPathComponent.hasSuffix(".vault.noindex"))
      } catch is CancellationError {
        try #require(phase == "save-cancel")
      } catch let failure as Failure {
        try #require(phase != "save-cancel" && phase != "save-change")
        if phase == "save-wrong" { try #require(failure.status == 412) }
        if phase == "save-session" { try #require(failure.status == 502) }
      }
      let names = try fm.contentsOfDirectory(atPath: parent.path)
      switch phase {
      case "save-link", "save-race":
        try #require(names == ["output"])
      case "save-change":
        try #require(names.count == 1 && names[0].hasSuffix(".vault.noindex"))
      default:
        try #require(names.isEmpty)
      }
      try #require(!fm.fileExists(atPath: history.path))
      print("PASS refused vault destination", phase)
    }
  }
#endif
