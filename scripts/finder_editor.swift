// Standalone disposable editor for the mounted AppKit lab. No application
// registration, visible windows, recent documents or clipboard access.
import AppKit
import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

final class Editor: NSDocument {
  nonisolated let snapshot = Mutex(Data())
  // Include an explicit per-revision extended attribute. AppKit also
  // writes its own metadata, but may coalesce it across quick saves.
  nonisolated static let revision = "org.mountly.editor-revision"
  nonisolated static func stamp(_ url: URL, _ bytes: Data) throws {
    let status = bytes.withUnsafeBytes {
      setxattr(url.path, revision, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    if status != 0 { throw EditorError("Failed to write revision attribute (\(errno))") }
    let value = String(decoding: bytes, as: UTF8.self)
    if value.hasPrefix("from editor ") {
      let label = value.dropFirst("from editor ".count).trimmingCharacters(in: .newlines)
      let tags = try PropertyListSerialization.data(
        fromPropertyList: ["Edição " + label + "\n4", "Café\n6", "Sem cor"],
        format: .binary, options: 0)
      let written = tags.withUnsafeBytes {
        setxattr(url.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
      }
      if written != 0 { throw EditorError("Failed to write tags (\(errno))") }
    }
  }
  nonisolated static func verify(_ url: URL, _ expected: Data) throws {
    var buffer = Data(count: expected.count)
    let count = buffer.withUnsafeMutableBytes {
      getxattr(url.path, revision, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard count == expected.count && buffer == expected else {
      throw EditorError("Wrong revision attribute on \(url.lastPathComponent)")
    }
  }
  nonisolated override func write(to url: URL, ofType typeName: String) throws {
    try super.write(to: url, ofType: typeName)
    try Self.stamp(url, snapshot.withLock { $0 })
  }
  override class var readableTypes: [String] { ["public.plain-text"] }
  override class var writableTypes: [String] { readableTypes }
  override class var preservesVersions: Bool { false }
  nonisolated override class var autosavesInPlace: Bool { true }
  nonisolated override func read(from data: Data, ofType typeName: String) throws {
    snapshot.withLock { $0 = data }
  }
  nonisolated override func data(ofType typeName: String) throws -> Data {
    snapshot.withLock { $0 }
  }
}
final class Controller: NSDocumentController {
  override func documentClass(forType typeName: String) -> AnyClass? { Editor.self }
  override func typeForContents(of url: URL) throws -> String { "public.plain-text" }
  override func noteNewRecentDocument(_ document: NSDocument) {}
  override func noteNewRecentDocumentURL(_ url: URL) {}
}

struct EditorError: Error, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
}
func require(_ condition: Bool, _ message: String) throws {
  if !condition { throw EditorError(message) }
}

@main @MainActor struct App {
  static let original = "Relatório #1.txt"
  static let duplicate = "Cópia + 2.txt"
  static let initial = "Initial text\n"
  static let edited = "Texto revisto — café\n"
  static let interim = "Rascunho salvo automaticamente\n"
  static let copy = "Exportado\n"
  static let exported = "Arquivo separado.txt"
  static let second = "Outro arquivo + 2\n"
  static let type = UTType.plainText.identifier
  static var stage = "startup"
  static func main() async {
    alarm(180)
    do {
      let controller = Controller()
      _ = NSApplication.shared.setActivationPolicy(.prohibited)
      try require(
        controller === NSDocumentController.shared, "Unexpected shared document controller")
      if CommandLine.arguments.count == 3 {
        let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let conflict = CommandLine.arguments[2] == "conflict"
        let editing = conflict || CommandLine.arguments[2] == "edit"
        let base = root.deletingLastPathComponent()
        let fixture = base.deletingLastPathComponent().lastPathComponent
        try require(
          base.lastPathComponent == "Volumes"
            && (fixture.hasPrefix("mountly-finder-")
              || (conflict && fixture.hasPrefix("mountly-alpine-")))
            && root.lastPathComponent.hasPrefix("Roundtrip-")
            && (editing || CommandLine.arguments[2] == "reopen"),
          "Expected the temporary fixture mount")
        var fs = statfs()
        try require(
          statfs(root.path, &fs) == 0 && fs.f_flags & UInt32(MNT_DONTBROWSE) != 0
            && (fs.f_flags & UInt32(MNT_RDONLY) == 0) == editing,
          "Wrong mount visibility or access mode")
        if conflict {
          try await conflicts(controller, at: root)
        } else {
          try await run(controller, at: root, editing: editing)
        }
        return
      }
      try require(CommandLine.arguments.count == 1, "Unexpected arguments")
      let root = FileManager.default.temporaryDirectory.appending(
        path: UUID().uuidString, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: root) }
      try Data(initial.utf8).write(to: root.appending(path: original), options: .withoutOverwriting)
      try await run(controller, at: root, editing: true)
      try await run(controller, at: root, editing: false)
    } catch {
      print("EDITOR FAIL", stage, error)
      exit(1)
    }
  }
  static func run(_ controller: Controller, at root: URL, editing: Bool) async throws {
    stage = "open panel"
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = [.plainText]
    panel.directoryURL = root
    try require(panel.directoryURL?.path == root.path && !panel.isVisible, "Wrong source folder")
    guard let selected = panel.directoryURL else { throw EditorError("No folder") }
    let source = selected.appending(path: original)
    let target = root.appending(path: duplicate)
    if editing {
      stage = "save panel"
      let save = NSSavePanel()
      save.allowedContentTypes = [.plainText]
      save.directoryURL = root
      save.nameFieldStringValue = duplicate
      try require(
        save.directoryURL?.path == root.path && !save.isVisible
          && save.nameFieldStringValue == duplicate, "Wrong destination")
      guard let chosen = save.directoryURL?.appending(path: save.nameFieldStringValue) else {
        throw EditorError("Missing destination")
      }
      try Editor.stamp(source, Data(initial.utf8))
      try await edit(controller, source: source, target: chosen)
    }
    for (file, expected) in [
      (source, edited), (target, second), (root.appending(path: exported), copy),
    ] {
      stage = "reopen \(file.lastPathComponent)"
      let item = try await open(controller, file, expecting: expected)
      close(item)
      try Editor.verify(file, Data(expected.utf8))
      try require(controller.documents.isEmpty, "Still has documents")
      stage = "coordinated read"
      var failure: NSError?
      var result: Data?
      NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &failure)
      { selected in
        result = try? Data(contentsOf: selected)
      }
      if let failure { throw failure }
      try require(result == Data(expected.utf8), "Wrong bytes during coordinated read")
    }
    try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Visible editor")
    print("PASS editor", editing ? "saving" : "reading")
  }
  static func open(_ controller: Controller, _ url: URL, expecting text: String) async throws
    -> Editor
  {
    let (doc, already) = try await controller.openDocument(withContentsOf: url, display: false)
    guard let item = doc as? Editor, !already, item.fileURL?.path == url.path,
      !item.isDocumentEdited
    else {
      throw EditorError("Unexpected document")
    }
    try require(item.snapshot.withLock { $0 == Data(text.utf8) }, "Read wrong contents")
    return item
  }
  static func replace(_ item: Editor, with next: String) throws {
    let contents = item.snapshot.withLock { String(decoding: $0, as: UTF8.self) }
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 150))
    view.isRichText = false
    view.string = contents
    view.insertText(next, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
    try require(view.string == next, "Text did not change")
    item.snapshot.withLock { $0 = Data(view.string.utf8) }
    item.updateChangeCount(.changeDone)
    try require(item.isDocumentEdited, "Editor didn't register changes")
  }
  static func close(_ item: Editor) {
    item.updateChangeCount(.changeCleared)
    item.close()
  }
  static func conflicts(_ controller: Controller, at root: URL) async throws {
    for (folder, operation) in [
      ("Auto", NSDocument.SaveOperationType.autosaveInPlaceOperation), ("Save", .saveOperation),
      ("Export", .saveToOperation), ("SaveAs", .saveAsOperation),
    ] {
      stage = "conflict " + folder
      let directory = root.appending(path: folder, directoryHint: .isDirectory)
      let source = directory.appending(path: "Report.txt")
      let isNew = operation == .saveToOperation || operation == .saveAsOperation
      let target = isNew ? directory.appending(path: "Copy.txt") : source
      let draft = "from editor " + folder + "\n"
      try Editor.stamp(source, Data("base-value".utf8))
      let item = try await open(controller, source, expecting: "base-value")
      defer { close(item) }
      try replace(item, with: draft)
      var failure: Error?
      do { try await item.save(to: target, ofType: type, for: operation) } catch { failure = error }
      print(
        "EDITOR CONFLICT", folder, (failure as NSError?)?.code ?? 0, "dirty", item.isDocumentEdited,
        "attached", item.fileURL?.path == source.path, "text",
        item.snapshot.withLock { $0 == Data(draft.utf8) })
      try require(
        failure != nil && item.isDocumentEdited && item.fileURL?.path == source.path
          && item.snapshot.withLock { $0 == Data(draft.utf8) },
        "Editor accepted conflict or discarded unsaved contents")
      try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Unexpected dialog")
    }
    print("PASS editor conflict handling")
  }
  static func edit(_ controller: Controller, source: URL, target: URL) async throws {
    stage = "open"
    let item = try await open(controller, source, expecting: initial)
    defer { close(item) }
    let (repeated, same) = try await controller.openDocument(withContentsOf: source, display: false)
    try require(same && repeated === item && controller.documents.count == 1, "Duplicate open")
    stage = "autosave"
    try replace(item, with: interim)
    try await item.save(to: source, ofType: type, for: .autosaveInPlaceOperation)
    try require(
      item.fileURL?.path == source.path && !item.hasUnautosavedChanges
        && (try Data(contentsOf: source)) == Data(interim.utf8), "Autosave incomplete")
    try Editor.verify(source, Data(interim.utf8))
    stage = "save"
    try replace(item, with: edited)
    try await item.save(to: source, ofType: type, for: .saveOperation)
    try require(item.fileURL?.path == source.path && !item.isDocumentEdited, "Wrong saved document")
    stage = "export"
    try replace(item, with: copy)
    let standalone = source.deletingLastPathComponent().appending(path: exported)
    try await item.save(to: standalone, ofType: type, for: .saveToOperation)
    try require(
      item.fileURL?.path == source.path && (try Data(contentsOf: standalone)) == Data(copy.utf8),
      "Save a Copy failed")
    stage = "save as"
    try replace(item, with: second)
    try await item.save(to: target, ofType: type, for: .saveAsOperation)
    try require(
      item.fileURL?.path == target.path && !item.isDocumentEdited, "Wrong document after Save As")
  }
}
