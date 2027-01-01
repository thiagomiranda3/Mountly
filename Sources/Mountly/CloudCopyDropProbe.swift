#if DEBUG
  import AppKit
  import MountCore
  import SwiftUI

  @MainActor extension CloudCopyWindowsProbe {
    @ViewBuilder private static func contents(_ flow: CloudCopyWindow) -> some View {
      switch flow {
      case let drive as GoogleDriveCopyWindow: GoogleDriveCopyView(flow: drive)
      case let one as OneDriveCopyWindow: OneDriveCopyView(flow: one)
      case let box as DropboxCopyWindow: DropboxCopyView(flow: box)
      default: EmptyView()
      }
    }

    static func exerciseDrop(_ panel: CloudCopyWindow, source: URL, other: URL, volume: URL)
      async throws
    {
      for paste in [false, true] {
        try await exerciseDrop(panel, source: source, other: other, volume: volume, paste: paste)
      }
    }

    private static func exerciseDrop(
      _ panel: CloudCopyWindow, source: URL, other: URL, volume: URL, paste: Bool
    ) async throws {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      func input(_ values: [String]) throws {
        board.clearContents()
        let items = values.map { value in
          let item = NSPasteboardItem()
          item.setString(value, forType: .fileURL)
          return item
        }
        guard board.writeObjects(items) else { throw Failure("Private pasteboard error") }
      }

      guard let host = panel.window.contentView else { throw Failure("No cloud copy view") }
      func find(in node: NSView) -> LocalDropSurface? {
        if let target = node as? LocalDropSurface { return target }
        for child in node.subviews { if let match = find(in: child) { return match } }
        return nil
      }
      func area() async throws -> LocalDropSurface {
        for _ in 0..<120 {
          host.layoutSubtreeIfNeeded()
          if let layer = find(in: host), layer.bounds.width > 300, layer.bounds.height > 45,
            !layer.wantsPeriodicDraggingUpdates()
          {
            return layer
          }
          try await Task.sleep(for: .milliseconds(15))
        }
        throw Failure("Missing document drop area")
      }

      let layer = try await area()
      try capture(contents(panel).frame(width: host.frame.width, height: host.frame.height), "cloud-drop-\(panel.connection.kind.rawValue)")
      try input([source.absoluteString, other.absoluteString])
      let probe = try paste ? LocalPasteProbe(layer, from: board) : nil
      try probe?.checkEditing()
      try probe?.send(.menu)
      guard !panel.working, panel.selection == nil, layer.operation(.copy, board).isEmpty, !layer.receive(.copy, board) else {
        throw Failure("Selected a subset of a drop")
      }
      for value in [
        "file://server/share/other", "file:///tmp/file%2Fchild", "https://example.invalid",
      ] {
        try input([value])
        guard !layer.receive(.copy, board), !panel.working else {
          throw Failure("Accepted invalid URL")
        }
      }

      let managed = volume.appending(path: "managed.txt", directoryHint: .notDirectory)
      try input([managed.absoluteString])
      if let probe {
        try probe.send(.voiceOver)
        try probe.checkInactive()
      } else if !layer.receive(.copy, board) {
        throw Failure("Missing async document check")
      }
      for _ in 0..<400 where panel.working { try await Task.sleep(for: .milliseconds(10)) }
      guard !panel.working, panel.selection == nil,
        panel.issue
          == L("O arquivo está em um volume do Mountly. Selecione uma cópia salva neste Mac.")
      else {
        throw Failure("Opened a managed volume as a local document")
      }
      panel.clear()

      let ready = try await area()
      try input([source.absoluteString])
      let count = board.changeCount
      guard !ready.receive(.move, board), !ready.receive(.link, board),
        ready.operation([.move, .copy], board) == .copy
      else { throw Failure("Unexpected drag operation") }
      if paste {
        let keyboard = try LocalPasteProbe(ready, from: board)
        try keyboard.send(.shortcut)
        try keyboard.checkInactive()
      } else if !ready.receive(.copy, board) {
        throw Failure("Missing drop")
      }
      guard panel.working, !ready.receive(.copy, board), board.changeCount == count
      else { throw Failure("Unexpected drag behavior during inspection") }
      try input([other.absoluteString])
      for _ in 0..<400 where panel.working { try await Task.sleep(for: .milliseconds(10)) }
      host.layoutSubtreeIfNeeded()
      guard !panel.working, !ready.receive(.copy, board), !panel.working,
        panel.selection?.name == source.lastPathComponent, panel.issue.isEmpty,
        panel.history == nil, !panel.showsOutcome, !panel.acceptsDrop,
        try Data(contentsOf: source) == Data("first".utf8),
        try Data(contentsOf: other) == Data("second".utf8)
      else { throw Failure("A second drop displaced the reviewed file") }
      panel.clear()
      if paste { print("PASS Command-V on the cloud window, editing focus, menu and accessibility") }
      print("PASS cloud copy AppKit drop to review, mixed/move/managed/busy/replacement refused")
    }
  }
#endif
