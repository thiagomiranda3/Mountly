#if DEBUG
  import AppKit
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  private struct TestPackage: Sendable, Equatable {
    let files: [String: Data]
    init(_ wrapper: FileWrapper) throws {
      let children = try #require(wrapper.fileWrappers)
      files = try children.mapValues { child in
        try #require(child.isRegularFile && !child.isSymbolicLink)
        return try #require(child.regularFileContents)
      }
    }
    var wrapper: FileWrapper {
      FileWrapper(
        directoryWithFileWrappers: files.mapValues { FileWrapper(regularFileWithContents: $0) })
    }
    static func note(_ revision: Int) -> Data { Data("Attachment \(revision) · café".utf8) }
    @MainActor static func make(_ revision: Int, in root: URL) throws -> Self {
      let url = root.appending(path: "Reference-\(revision).rtfd", directoryHint: .isDirectory)
      let text = NSMutableAttributedString(string: "Title \(revision)\n")
      let attachment = FileWrapper(regularFileWithContents: note(revision))
      attachment.preferredFilename = "Nota \(revision).txt"
      text.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: attachment)))
      let result = try text.fileWrapper(
        from: NSRange(location: 0, length: text.length),
        documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd])
      try result.write(to: url, options: .atomic, originalContentsURL: nil)
      let sample = try Self(result)
      try sample.require(url, revision: revision)
      return sample
    }
    @MainActor func require(_ url: URL, revision: Int) throws {
      let model = try NSAttributedString(
        url: url, options: [.documentType: NSAttributedString.DocumentType.rtfd],
        documentAttributes: nil)
      try #require(model.string == "Title \(revision)\n\u{fffc}")
      let item = try #require(
        model.attribute(.attachment, at: model.length - 1, effectiveRange: nil) as? NSTextAttachment
      )
      try #require(item.fileWrapper?.regularFileContents == Self.note(revision))
      let actual = try TestPackage(FileWrapper(url: url, options: .immediate))
      try #require(actual == self)
    }
  }

  private final class TestPackageDocument: NSDocument {
    nonisolated let current = Mutex<TestPackage?>(nil)
    nonisolated override func read(from fileWrapper: FileWrapper, ofType typeName: String) throws {
      let package = try TestPackage(fileWrapper)
      current.withLock { $0 = package }
    }
    nonisolated override func fileWrapper(ofType typeName: String) throws -> FileWrapper {
      let snapshot = current.withLock { $0 }
      return try #require(snapshot).wrapper
    }
    @MainActor static func save(
      _ source: URL, to destination: URL, before initial: TestPackage, after final: TestPackage
    ) throws {
      let doc = TestPackageDocument()
      defer {
        doc.fileURL = nil
        doc.close()
      }
      let type = "com.apple.rtfd"
      doc.fileType = type
      try doc.read(from: source, ofType: type)
      try #require(doc.current.withLock { $0 } == initial)
      doc.fileURL = source
      doc.current.withLock { $0 = final }
      try doc.writeSafely(
        to: destination, ofType: type,
        for: source == destination ? .saveOperation : .saveAsOperation)
    }
  }

  @Test @MainActor func finderPackageLocalAppKitControl() throws {
    let fm = FileManager.default
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let old = try TestPackage.make(1, in: folder)
    let edit = try TestPackage.make(2, in: folder)
    let source = folder.appending(path: "Reference-1.rtfd", directoryHint: .isDirectory)
    let other = folder.appending(path: "New Copy.rtfd", directoryHint: .isDirectory)
    try TestPackageDocument.save(source, to: other, before: old, after: edit)
    try old.require(source, revision: 1)
    try edit.require(other, revision: 2)
    try TestPackageDocument.save(source, to: source, before: old, after: edit)
    try edit.require(source, revision: 2)
    try old.wrapper.write(to: source, options: .atomic, originalContentsURL: source)
    try old.require(source, revision: 1)
  }

  extension FinderRoundTrip {
    func exercisePackages() async throws {
      let before = try await TestPackage.make(1, in: root)
      let after = try await TestPackage.make(2, in: root)
      let original = root.appending(path: "Reference-1.rtfd", directoryHint: .isDirectory)
      for kind in fixtureProviders {
        let p = try profile(kind, hidden: true, writable: true)
        try await mounted(p) { point, _ in
          for label in ["Source", "Atomic", "Editor"] {
            try FileManager.default.copyItem(
              at: original, to: point.appending(path: label + ".rtfd", directoryHint: .isDirectory))
          }
        }
        let warnings = Mutex<[String]>([])
        let confirmed = Mutex<[String]>([])
        let successful = kind == .s3 ? [] : ["New", "SaveAs"]
        let saves = ["New", "SaveAs", "Atomic", "Editor"]
        try await mounted(
          p,
          observe: { event in
            switch event.stage {
            case .refused(let message):
              #expect(message == FinderDocumentSave.packageRefused.localizedDescription)
              #expect(!event.localCopyVerified)
              warnings.withLock { $0.append(event.path) }
            case .receiving, .progress: break
            case .confirmed:
              if !event.provisional {
                confirmed.withLock { $0.append(event.path) }
              }
            default:
              Issue.record("Unexpected event \(event.path) \(event.stage)")
            }
          },
          test: { point, _ in
            for op in saves {
              let dest = point.appending(path: op + ".rtfd", directoryHint: .isDirectory)
              let source =
                op == "SaveAs"
                ? point.appending(path: "Source.rtfd", directoryHint: .isDirectory) : dest
              if op != "New" { try await before.require(source, revision: 1) }
              do {
                if op == "New" || op == "Atomic" {
                  try after.wrapper.write(
                    to: dest, options: .atomic, originalContentsURL: op == "New" ? nil : source)
                } else {
                  try await TestPackageDocument.save(source, to: dest, before: before, after: after)
                }
                try #require(successful.contains(op))
                try await after.require(dest, revision: 2)
                print("RTFD SAVED", kind.rawValue, op)
              } catch let error as CocoaError where error.code == .fileWriteNoPermission {
                #expect(!successful.contains(op))
                print("RTFD REFUSED", kind.rawValue, op)
              }
            }
          })
        let denied = saves.filter { !successful.contains($0) }.map { $0 + ".rtfd" }
        #expect(warnings.withLock { $0 } == denied)
        let results = confirmed.withLock { $0 }
        print("RTFD CONFIRM", kind.rawValue, results)
        let expected = kind == .s3 ? [] : ["New.rtfd", "SaveAs.rtfd", "._SaveAs.rtfd"]
        #expect(results == expected)
        try await challengePackageCleanup(p)
        let q = try profile(kind, hidden: true, writable: false)
        try await mounted(q) { point, _ in
          for label in ["Source", "Atomic", "Editor"] {
            let target = point.appending(path: label + ".rtfd", directoryHint: .isDirectory)
            try await before.require(target, revision: 1)
            print("RTFD REOPEN", kind.rawValue, label)
          }
          for label in ["New", "SaveAs"] {
            let target = point.appending(path: label + ".rtfd", directoryHint: .isDirectory)
            if successful.contains(label) {
              try await after.require(target, revision: 2)
              print("RTFD REOPEN", kind.rawValue, label)
            } else {
              #expect(!FileManager.default.fileExists(atPath: target.path))
            }
          }
        }
        #expect(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
      }
    }

    /// Exercise clients that displace the original before creating a new
    /// wrapper and peers that arrive between the refusal and AppKit cleanup.
    private func challengePackageCleanup(_ p: Profile) async throws {
      let account = Account(p, secret: "test-only")
      let refusals = Mutex<[String]>([])
      let client = try await NetworkVolume(
        Storage(account), logs: root.appending(path: "journal")
      ) { event in
        switch event.stage {
        case .refused:
          refusals.withLock { $0.append(event.path) }
        case .moveFailed:
          Issue.record("An early package refusal must not report an uncertain S3 move")
        default: break
        }
      }
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      var move = native
      move["Destination"] =
        client.root.appendingPathComponent("Source.rtfd.sb-b206767f-gi2QWX").absoluteString
      let parked = try await client.call("MOVE", "Source.rtfd", move)
      #expect(parked.status == 403)
      let folder = "(A Document Being Saved By Example)"
      let created = try await client.call("MKCOL", folder, native)
      try #require(created.status == 201)
      let stage = try await client.call("MKCOL", folder.appendingRemote("Custom"), native)
      try #require(stage.status == 403)
      #expect(refusals.withLock { $0 } == ["Source.rtfd", "Custom"])
      let other = folder.appendingRemote("Another client.txt")
      let peer = root.appending(path: "peer-package-" + p.kind.rawValue)
      try Data("Keep me".utf8).write(to: peer, options: .withoutOverwriting)
      try Remote(account).call(p.url(other), upload: peer)
      for path in [other, folder, folder] {
        let removed = try await client.call("DELETE", path, native)
        #expect(removed.status == 403)
      }
      print("RTFD PROTECTED", p.kind.rawValue, "original and late arrival")
    }
  }
#endif
