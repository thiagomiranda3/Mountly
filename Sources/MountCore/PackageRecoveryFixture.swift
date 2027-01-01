#if DEBUG
  import Foundation

  extension PendingUpload {
    /// Real journals for the recovery menu in the disposable smoke app.
    package static func packageFixture(_ profile: Profile, files: [String: Data]) throws -> Self {
      guard Journal.root.lastPathComponent == "TestPending", profile.kind == .demo,
        CommandLine.arguments.contains("--smoke-test"), files.count == 2
      else { throw FinderPackageReceipt.invalid }
      var records = [PendingUpload]()
      var held = [Journal]()
      var text: Journal?
      for (name, content) in files {
        guard validComponent(name) else { throw FinderPackageReceipt.invalid }
        let path = "(A Document Being Saved By Lab)/Relatório.rtfd/" + name
        let log = try Journal(profile: profile, path: path, size: Int64(content.count), version: "")
        let writer = try JournalWriter(log)
        try writer.write(contentsOf: content)
        try writer.finish()
        let digest = try log.files.verifiedDigest(log.file)
        try log.beginUpload(digest)
        try log.awaitDocument("Relatório.rtfd/" + name, digest: digest)
        if name == "TXT.rtf" { text = log }
        records.append(try PendingUpload(folder: log.folder))
        held.append(log)
      }
      guard let text else { throw FinderPackageReceipt.invalid }
      try text.recordPackage(FinderPackageReceipt(members: records))
      return try withExtendedLifetime(held) { try PendingUpload(folder: text.folder) }
    }
  }
#endif
