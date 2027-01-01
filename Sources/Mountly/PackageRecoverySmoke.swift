#if DEBUG
  import AppKit
  import MountCore
  import SwiftUI
  import UniformTypeIdentifiers

  extension PendingMeter {
    private static func packedAttributes(in root: URL, contents: Data) throws -> Data {
      let original = root.appending(path: "Original.txt")
      let packed = root.appending(path: "Attributes.data")
      try contents.write(to: original, options: .withoutOverwriting)
      let tags = try PropertyListSerialization.data(
        fromPropertyList: ["Projetos\n6", "Mês\n4"], format: .binary, options: 0)
      guard
        tags.withUnsafeBytes({
          setxattr(
            original.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, $0.count, 0,
            XATTR_CREATE)
        }) == 0,
        copyfile(
          original.path, packed.path, nil,
          copyfile_flags_t(COPYFILE_XATTR | COPYFILE_PACK | COPYFILE_EXCL)) == 0
      else { throw Failure("AppleDouble setup failed") }
      return try Data(contentsOf: packed)
    }

    @MainActor static func recoverGroup(_ model: Manager, document: Bool) async throws {
      let fm = FileManager.default
      var p = Profile()
      p.kind = .demo
      p.name = document ? "Document-Test" : "RTFD-Test"
      let id = p.id
      let pending = Journal.root.appending(path: id.uuidString)
      let root = URL.temporaryDirectory.appending(
        path: UUID().uuidString, directoryHint: .isDirectory)
      guard Journal.root.lastPathComponent == "TestPending", !fm.fileExists(atPath: pending.path)
      else { throw Failure("Expected an empty test journal") }
      try fm.createDirectory(at: root, withIntermediateDirectories: false)
      defer {
        try? fm.removeItem(at: root)
        try? fm.removeItem(at: pending)
      }
      try model.save(Account(p))
      let content = Data("draft attachment".utf8)
      let wrapper = FileWrapper(regularFileWithContents: content)
      wrapper.preferredFilename = "Nota.txt"
      let value = NSMutableAttributedString(string: "Text\n")
      value.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
      let options: [NSAttributedString.DocumentAttributeKey: Any] = [
        .documentType: NSAttributedString.DocumentType.rtfd
      ]
      let source = try value.fileWrapper(
        from: NSRange(location: 0, length: value.length), documentAttributes: options)
      guard let children = source.fileWrappers else { throw Failure("Missing RTFD contents") }
      let files =
        document
        ? [
          "Relatório.txt": content,
          "._Relatório.txt": try packedAttributes(in: root, contents: content),
        ]
        : children.compactMapValues(\.regularFileContents)
      let record = try PendingUpload.recoveryFixture(p, files: files, document: document)
      model.refreshPending()
      await model.waitForPending()
      guard let name = document ? record.pairedDocument : record.packageDestination,
        name == (document ? "Relatório.txt" : "Relatório.rtfd"), model.pendingCount(id) == 2
      else { throw Failure("Missing paired journals") }
      let setup = document ? model.documentPanel(name) : model.packagePanel(name)
      guard setup.nameFieldStringValue == (document ? L("Recuperado") + " - Relatório" : name),
        document || setup.allowedContentTypes == [.rtfd], !setup.isVisible, !setup.message.isEmpty
      else { throw Failure("Incorrect save panel") }
      let before = rendered
      let view = NSHostingView(
        rootView: ScrollView {
          VStack(alignment: .leading, spacing: 12) { PendingRows(model: model, id: id) }
        }.frame(width: 336, height: 360).padding(16).background(
          Color(nsColor: .windowBackgroundColor)))
      view.frame.size = view.fittingSize
      view.layoutSubtreeIfNeeded()
      try await waitForRows(after: before, view: view)
      try await Task.sleep(for: .milliseconds(100))
      view.layoutSubtreeIfNeeded()
      try savePreview(view, name: document ? "pending-document" : "pending-package")
      let url = root.appending(path: setup.nameFieldStringValue, directoryHint: .isDirectory)
      func export(_ panel: HeldFilePanel) -> Task<Void, Never>? {
        document
          ? model.exportDocument(record, id: id, choosing: panel)
          : model.exportPackage(record, id: id, choosing: panel)
      }
      for attempt in ["cancel", "collision", "copy"] {
        let panel = HeldFilePanel()
        guard let task = export(panel) else {
          throw Failure("Package recovery not available")
        }
        try await panel.waitUntilShown()
        guard export(HeldFilePanel()) == nil else {
          throw Failure("Two parallel recovery panels")
        }
        if attempt == "collision" { try content.write(to: url, options: .withoutOverwriting) }
        panel.finish(attempt == "cancel" ? nil : url)
        await task.value
        guard model.canReviewPending(id), model.pendingCount(id) == 2 else {
          throw Failure("Pending entries became inaccessible")
        }
        if attempt == "cancel" {
          guard model.alert == nil, !fm.fileExists(atPath: url.path) else {
            throw Failure("Export on cancel")
          }
        } else if attempt == "collision" {
          guard model.alert != nil, try Data(contentsOf: url) == content else {
            throw Failure("Overwrote a peer")
          }
          model.alert = nil
          try fm.removeItem(at: url)
        } else if document {
          let recovered = url.appending(path: name)
          let values = try recovered.resourceValues(forKeys: [.tagNamesKey])
          guard model.alert == nil, Set(values.tagNames ?? []) == ["Projetos", "Mês"],
            try Data(contentsOf: recovered) == content,
            try Data(contentsOf: url.appending(path: name + ".appledouble")) == files["._" + name]
          else { throw Failure(model.alert ?? "Document or attributes differ") }
        } else {
          guard model.alert == nil else { throw Failure(model.alert ?? "Package export failed") }
          let restored = try NSAttributedString(
            url: url, options: [.documentType: NSAttributedString.DocumentType.rtfd],
            documentAttributes: nil)
          guard restored.string == value.string,
            let attachment = restored.attribute(
              .attachment, at: restored.length - 1, effectiveRange: nil) as? NSTextAttachment,
            attachment.fileWrapper?.regularFileContents == content
          else { throw Failure("Wrong restored package") }
        }
      }
      print(
        document
          ? "PASS recovery panel document, cancellation, duplicate, name conflict, text, tags and attributes"
          : "PASS recovery panel RTFD hidden setup, cancellation, duplicate, name conflict, text and attachment"
      )
    }
  }
#endif
