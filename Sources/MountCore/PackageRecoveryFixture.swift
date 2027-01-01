#if DEBUG
  import Foundation

  extension PendingUpload {
    /// Real journals for the recovery menu in the disposable smoke app.
    package static func recoveryFixture(_ profile: Profile, files: [String: Data], document: Bool)
      throws -> Self
    {
      guard Journal.root.lastPathComponent == "TestPending", profile.kind == .demo,
        CommandLine.arguments.contains("--smoke-test"), files.count == 2
      else { throw FinderPackageReceipt.invalid }
      var records = [PendingUpload]()
      var held = [Journal]()
      var text: Journal?
      var attributes: Journal?
      for (name, content) in files {
        guard validComponent(name) else { throw FinderPackageReceipt.invalid }
        let target = document ? name : "Relatório.rtfd/" + name
        let path = "(A Document Being Saved By Lab)/" + target
        let log = try Journal(profile: profile, path: path, size: Int64(content.count), version: "")
        let writer = try JournalWriter(log)
        try writer.write(contentsOf: content)
        try writer.finish()
        let digest = try log.files.verifiedDigest(log.file)
        try log.beginUpload(digest)
        try log.awaitDocument(target, digest: digest)
        if name == (document ? "Relatório.txt" : "TXT.rtf") { text = log }
        if name == "._Relatório.txt" { attributes = log }
        records.append(try PendingUpload(folder: log.folder))
        held.append(log)
      }
      guard let text else { throw FinderPackageReceipt.invalid }
      if document {
        guard let attributes else { throw FinderDocumentReceipt.invalid }
        try text.pairDocument(with: attributes, for: profile)
      } else {
        try text.recordPackage(FinderPackageReceipt(members: records))
      }
      return try withExtendedLifetime(held) { try PendingUpload(folder: text.folder) }
    }
  }
#endif
