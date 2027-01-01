#if DEBUG
  import AppKit
  import MountCore

  /// Exercise the same AppKit receiver that accepts Finder drags. A private
  /// pasteboard keeps the user's clipboard out of both sides of the test.
  @MainActor func exerciseLocalDrop(
    _ model: Manager, origin: MountedOrigin, storage: Storage, source: URL
  ) async throws {
    try await PromiseDropProbe.exerciseFailures()
    for input in [ProbeMode.drag, .paste, .attachments] {
      try await exerciseLocalDrop(
        model, origin: origin, storage: storage, source: source, mode: input)
    }
  }

  private enum ProbeMode { case drag, paste, attachments }

  @MainActor private func exerciseLocalDrop(
    _ model: Manager, origin: MountedOrigin, storage: Storage, source: URL, mode: ProbeMode
  ) async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let window = TransferPreviewWindow(
      model,
      content: LocalDropView(
        model: model, origin: origin, storage: storage, directory: "Trabalhos"))
    model.transferPreview = window
    defer { window.window.close() }
    window.window.setContentSize(NSSize(width: 640, height: 430))
    guard let view = window.window.contentView else { throw Failure("No drop view") }
    func find<V: NSView>(_ kind: V.Type, in node: NSView) -> V? {
      if let match = node as? V { return match }
      for item in node.subviews { if let match = find(kind, in: item) { return match } }
      return nil
    }
    func input(_ files: [String?]) throws {
      board.clearContents()
      let items = files.map { file in
        let item = NSPasteboardItem()
        if let file {
          item.setString(source.appendingPathComponent(file).absoluteString, forType: .fileURL)
        } else {
          item.setString("not a file", forType: .string)
        }
        return item
      }
      guard board.writeObjects(items) else { throw Failure("Private pasteboard error") }
    }
    view.layoutSubtreeIfNeeded()
    for _ in 0..<80 {
      if let layer = find(LocalDropSurface.self, in: view), layer.bounds.width > 300 { break }
      try await Task.sleep(for: .milliseconds(25))
      view.layoutSubtreeIfNeeded()
    }
    guard let layer = find(LocalDropSurface.self, in: view), layer.bounds.width > 300,
      layer.bounds.height > 75, !layer.wantsPeriodicDraggingUpdates()
    else { throw Failure("Missing drag receiver") }
    try savePreview(view, name: "finder-selection")
    let old = storage.transportHealth.operations["PUT", default: 0]
    let paste = mode == .paste
    if mode == .attachments { try PromiseDropProbe.checkTypes(layer) }
    let probe = try paste ? LocalPasteProbe(layer, from: board) : nil
    try probe?.checkEditing()
    try input(["Cartaz.pdf", nil])
    try probe?.send(.menu)
    guard !layer.receive(.copy, board) else { throw Failure("Accepted partial drop") }
    try input(["Cartaz.pdf", "Cartaz.pdf"])
    try probe?.send(.voiceOver)
    guard !layer.receive(.copy, board) else { throw Failure("Accepted duplicate drop") }
    try input(["Cartaz.pdf", "Resumo.txt", "existente.txt"])
    let changes = board.changeCount
    guard !layer.receive(.move, board), !layer.receive(.link, board),
      layer.operation([.copy, .move], board) == .copy
    else { throw Failure("Wrong drag operation") }
    if let probe {
      try probe.send(.shortcut)
      try probe.checkInactive()
    } else if mode == .attachments {
      let drop = try PromiseDropProbe.sample(["Calendário.txt", "Novo resumo.txt", "existente.txt"])
      guard layer.acceptDrop(drop), !layer.receive(.copy, board) else {
        throw Failure("Missing promise drop or concurrent selection")
      }
    } else if !layer.receive(.copy, board) {
      throw Failure("Did not forward a copy")
    }
    for _ in 0..<200 {
      view.layoutSubtreeIfNeeded()
      if find(NSTableView.self, in: view)?.numberOfRows == 3 { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    try await Task.sleep(for: .milliseconds(100))
    view.layoutSubtreeIfNeeded()
    guard find(NSTableView.self, in: view)?.numberOfRows == 3,
      find(LocalDropSurface.self, in: view) == nil, board.changeCount == changes,
      storage.transportHealth.operations["PUT", default: 0] == old,
      model.copies[origin.id] == nil, try await storage.list("Trabalhos").count == 1,
      try Data(contentsOf: source.appendingPathComponent("Cartaz.pdf")) == Data("from Mac".utf8)
    else { throw Failure("Drop changed data or included unselected items") }
    if mode == .attachments {
      try savePreview(view, name: "attachments-selected")
      print("PASS simulated attachment delivery, three review rows, no S3 upload")
      return
    }
    try savePreview(view, name: "finder-selected")
    if paste { print("PASS Command-V on the S3 window, editing focus, menu and accessibility") }
    print(
      "PASS AppKit copy only, mixed and repeated items refused, three selected rows and no upload")
  }
#endif
