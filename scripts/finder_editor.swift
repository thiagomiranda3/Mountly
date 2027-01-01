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
  // Resolve the live ATTR entries, never old bytes in padding.
  nonisolated static func checkedSidecar(_ url: URL, expected: Data, mismatch: Data? = nil) throws
    -> String
  {
    let sidecar = url.deletingLastPathComponent().appending(
      component: "._" + url.lastPathComponent)
    let data = try Data(contentsOf: sidecar)
    let error = EditorError("Invalid attribute table on \(url.lastPathComponent)")
    guard data.count == 4096, data.prefix(8).elementsEqual([0, 5, 22, 7, 0, 2, 0, 0]),
      data[84..<88].elementsEqual("ATTR".utf8)
    else { throw error }
    func uint(_ pos: Int, _ width: Int = 4) -> Int {
      data[pos..<(pos + width)].reduce(0) { ($0 << 8) | Int($1) }
    }
    let start = uint(96)
    let end = start + uint(100)
    let count = uint(118, 2)
    guard (1..<64).contains(count), start > 120, start < end, end <= 3810 else { throw error }
    var cursor = 120
    var entries = [String: Range<Int>]()
    for _ in 0..<count {
      guard cursor + 11 < start else { throw error }
      let pos = uint(cursor)
      let length = uint(cursor + 4)
      let stop = cursor + 11 + Int(data[cursor + 10])
      let region = pos..<(pos + length)
      guard start <= pos, pos + length <= end, stop > cursor + 12, stop <= start,
        data[stop - 1] == 0, !entries.values.contains(where: { $0.overlaps(region) }),
        let name = String(bytes: data[(cursor + 11)..<(stop - 1)], encoding: .utf8),
        entries[name] == nil
      else { throw error }
      entries[name] = region
      cursor = (stop + 3) & ~3
    }
    guard cursor == start, let field = entries[revision],
      entries.values.reduce(0, { $0 + $1.count }) == end - start,
      data[field] == expected
    else { throw error }
    guard let mismatch, entries.count == 2, entries["com.apple.lastuseddate#PS"]?.count == 16
    else { return "\(field.lowerBound)" }
    let prior = (120 + 11 + revision.utf8.count + 1 + 3) & ~3
    let fromTable =
      prior + mismatch.count <= start && data[prior..<(prior + mismatch.count)] == mismatch
    return "\(prior)/\(field.lowerBound) index=\(fromTable)"
  }

  nonisolated static func verify(_ url: URL, _ expected: Data, fixedSize: Bool = false) throws {
    // Normal callers measure first and check the length again at the
    // end, like MacMetadata. Also probe callers with a fixed-size field.
    if !fixedSize {
      let names = MacAttributeValue.names { listxattr(url.path, $0, $1, XATTR_NOFOLLOW) }
      guard names?.contains(revision) == true else {
        throw EditorError("Missing revision or invalid attribute list")
      }
    }
    let length =
      fixedSize ? expected.count : getxattr(url.path, revision, nil, 0, 0, XATTR_NOFOLLOW)
    guard length == expected.count else {
      throw EditorError("Unexpected attribute length: \(length)")
    }
    var buffer = Data(count: length)
    var first = Data()
    var count = -1
    var again = -1
    var failure: Int32 = 0
    var secondFailure: Int32 = 0
    let stable = buffer.withUnsafeMutableBytes { bytes in
      count = getxattr(url.path, revision, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
      if count < 0 { failure = errno }
      first = Data(bytes)
      return MacAttributeValue.confirm(bytes) { reread in
        again = getxattr(url.path, revision, reread.baseAddress, reread.count, 0, XATTR_NOFOLLOW)
        if again < 0 { secondFailure = errno }
        return again
      }
    }
    // Never retry a failed sample, even if a subsequent lookup succeeded.
    let final = getxattr(url.path, revision, nil, 0, 0, XATTR_NOFOLLOW)
    guard
      count == expected.count && stable && buffer == expected && first == expected
        && final == expected.count
    else {
      let moment = Int64(Date().timeIntervalSince1970 * 1000)
      let mismatches = zip(first, expected).filter { $0 != $1 }.count
      let zeros = first.filter { $0 == 0 }.count
      let recovered = again == expected.count && buffer == expected
      let info =
        (try? checkedSidecar(url, expected: expected, mismatch: first == expected ? buffer : first))
        ?? "unavailable"
      throw EditorError(
        "Wrong revision attribute on \(url.lastPathComponent), first=\(count)/\(failure), "
          + "expected=\(expected.count), final=\(final), second=\(again)/\(secondFailure), recovered=\(recovered), "
          + "mismatches=\(mismatches), zeros=\(zeros), ms=\(moment), stable=\(stable), "
          + "offsets=\(info)")
    }
  }
  nonisolated override func read(from url: URL, ofType typeName: String) throws {
    try super.read(from: url, ofType: typeName)
    try Self.verify(url, snapshot.withLock { $0 })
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
        } else if let raw = ProcessInfo.processInfo.environment["MOUNTLY_EDITOR_ROUNDS"] {
          guard let count = Int(raw), (1...40).contains(count) else {
            throw EditorError("Invalid number of editor rounds")
          }
          alarm(UInt32(max(180, count * 15)))
          var failures = 0
          for index in 0..<count {
            let folder = root.appending(path: "Round-\(index)", directoryHint: .isDirectory)
            do {
              try await run(controller, at: folder, editing: editing)
            } catch {
              print("EDITOR ROUND FAIL", index, stage, error)
              failures += 1
              if !controller.documents.isEmpty { throw error }
            }
          }
          try require(failures == 0, "Failed \(failures) of \(count) editor rounds")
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
  // Compare the advisory lock used by ordinary AppleDouble access with
  // two independent opens of our own disposable document. No writes.
  static func checkLocks(_ file: URL) throws {
    let first = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard first >= 0 else { throw EditorError("First probe open failed") }
    defer { Darwin.close(first) }
    let next = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard next >= 0 else { throw EditorError("Second probe open failed") }
    defer { Darwin.close(next) }
    let shared = flock(first, LOCK_SH | LOCK_NB) == 0
    let error = shared ? (flock(next, LOCK_EX | LOCK_NB) != 0 ? errno : 0) : errno
    let local = CommandLine.arguments.count == 1
    print("EDITOR LOCK", local ? "local" : "volume", "shared", shared, "exclusive", error)
    if local { try require(shared && error == EWOULDBLOCK, "Expected local advisory locks") }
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
      if ProcessInfo.processInfo.environment["MOUNTLY_EDITOR_TRACE"] == "1" {
        try checkLocks(source)
      }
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
      stage = "closed " + file.lastPathComponent
      let bytes = Data(expected.utf8)
      let coordinatedFirst =
        ProcessInfo.processInfo.environment["MOUNTLY_EDITOR_COORDINATED"] == "1"
      if !coordinatedFirst {
        if CommandLine.arguments.count == 3 { _ = try Editor.checkedSidecar(file, expected: bytes) }
        try Editor.verify(file, bytes)
      }
      try require(controller.documents.isEmpty, "Still has documents")
      stage = "coordinated read \(file.lastPathComponent)"
      var failure: NSError?
      var result: Result<Data, Error>?
      NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &failure)
      { selected in
        result = Result {
          // Exercise both orders. A client can ask for an attribute
          // before opening the data fork or after reading it.
          if coordinatedFirst { try Editor.verify(selected, bytes, fixedSize: true) }
          let contents = try Data(contentsOf: selected)
          if !coordinatedFirst { try Editor.verify(selected, bytes) }
          return contents
        }
      }
      if let failure { throw failure }
      try require(try result?.get() == bytes, "Wrong bytes during coordinated read")
      if coordinatedFirst {
        stage = "after coordinated read \(file.lastPathComponent)"
        try Editor.verify(file, bytes)
        if CommandLine.arguments.count == 3 { _ = try Editor.checkedSidecar(file, expected: bytes) }
      }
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
