#if DEBUG
  import AppKit
  import MountCore
  import SwiftUI
  import UniformTypeIdentifiers

  extension PendingMeter {
    @MainActor static func recoverPackage(_ model: Manager) async throws {
      let fm = FileManager.default
      var p = Profile()
      p.kind = .demo
      p.name = "RTFD-Test"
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
      let files = children.compactMapValues(\.regularFileContents)
      let record = try PendingUpload.packageFixture(p, files: files)
      model.refreshPending()
      await model.waitForPending()
      guard let name = record.packageDestination, name == "Relatório.rtfd",
        model.pendingCount(id) == 2
      else { throw Failure("Missing RTFD journal") }
      let setup = model.packagePanel(name)
      guard setup.nameFieldStringValue == name, setup.allowedContentTypes == [.rtfd],
        !setup.isVisible, !setup.message.isEmpty
      else { throw Failure("Incorrect RTFD save panel") }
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
      try savePreview(view, name: "pending-package")
      let url = root.appending(path: name, directoryHint: .isDirectory)
      for attempt in ["cancel", "collision", "copy"] {
        let panel = HeldFilePanel()
        guard let task = model.exportPackage(record, id: id, choosing: panel) else {
          throw Failure("Package recovery not available")
        }
        try await panel.waitUntilShown()
        guard model.exportPackage(record, id: id, choosing: HeldFilePanel()) == nil else {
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
        "PASS recovery panel RTFD hidden setup, cancellation, duplicate, name conflict, text and attachment"
      )
    }
  }
#endif
