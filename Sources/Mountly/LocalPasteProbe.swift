#if DEBUG
  import AppKit
  import MountCore

  private final class ChangingSelection: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
      _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
      provideDataForType type: NSPasteboard.PasteboardType
    ) {
      item.setString("file:///tmp/Before.txt", forType: type)
      pasteboard?.clearContents()
      pasteboard?.setString("file:///tmp/After.txt", forType: .fileURL)
    }
  }

  /// Ask the actual (hidden) hosting window to dispatch a key equivalent.
  /// Never post an event to the user session or read the general pasteboard.
  @MainActor final class LocalPasteProbe {
    enum Command { case shortcut, menu, voiceOver }

    private let area: LocalDropSurface
    private let window: NSWindow
    private let board: NSPasteboard
    private var reads = 0

    init(_ area: LocalDropSurface, from board: NSPasteboard) throws {
      guard let window = area.window, window.makeFirstResponder(nil) else {
        throw Failure("Missing paste target")
      }
      self.area = area
      self.window = window
      self.board = board
      area.testPasteboard = { [weak self] in
        self?.reads += 1
        return board
      }
    }

    private func key(
      _ modifiers: NSEvent.ModifierFlags = .command, repeated: Bool = false,
      letter: String = "v"
    ) throws -> NSEvent {
      guard
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: letter,
          charactersIgnoringModifiers: letter, isARepeat: repeated, keyCode: 9)
      else { throw Failure("No paste key equivalent") }
      return event
    }

    private func checkChangedSelection() throws {
      let scratch = NSPasteboard.withUniqueName()
      defer { scratch.releaseGlobally() }
      let provider = ChangingSelection()
      let item = NSPasteboardItem()
      guard item.setDataProvider(provider, forTypes: [.fileURL]), scratch.writeObjects([item])
      else { throw Failure("Could not set up a changing pasteboard") }
      let before = scratch.changeCount
      let selection = withExtendedLifetime(provider) { try? FinderSelection.input(scratch) }
      guard selection == nil, scratch.changeCount != before,
        scratch.string(forType: .fileURL) == "file:///tmp/After.txt"
      else { throw Failure("Did not refuse a replacement during a paste") }
    }

    func checkEditing() throws {
      try checkChangedSelection()
      guard let root = window.contentView else { throw Failure("No paste window") }
      for flags: NSEvent.ModifierFlags in [[], .control, [.command, .option], [.command, .shift]] {
        guard !area.performKeyEquivalent(with: try key(flags)) else {
          throw Failure("Consumed an unrelated key")
        }
      }
      guard !area.performKeyEquivalent(with: try key(letter: "c")),
        area.performKeyEquivalent(with: try key(repeated: true)), reads == 0
      else { throw Failure("Clipboard read on copy or key repeat") }

      let text = NSTextView(frame: .zero)
      root.addSubview(text)
      defer {
        window.makeFirstResponder(nil)
        text.removeFromSuperview()
      }
      guard window.makeFirstResponder(text), window.firstResponder === text,
        !area.performKeyEquivalent(with: try key()), !area.accessibilityPerformPress(), reads == 0
      else { throw Failure("Intercepted editing in a text view") }
    }

    func send(_ command: Command) throws {
      let generation = board.changeCount
      let before = reads
      switch command {
      case .shortcut:
        guard window.firstResponder === window,
          window.performKeyEquivalent(with: try key())
        else { throw Failure("Window did not forward Command-V to the file receiver") }
      case .menu:
        guard
          let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
            pressure: 1),
          let item = area.menu(for: event)?.items.first, item.title == L("Colar do Finder"),
          item.keyEquivalent == "v", item.target === area, let action = item.action,
          NSApp.sendAction(action, to: area, from: item)
        else { throw Failure("Context menu did not dispatch Paste") }
      case .voiceOver:
        guard area.accessibilityPerformPress() else { throw Failure("Missing accessible paste") }
      }
      guard reads == before + 1, board.changeCount == generation else {
        throw Failure("Paste did not read exactly one selection")
      }
    }

    func checkInactive() throws {
      let before = reads
      guard !area.performKeyEquivalent(with: try key()), !area.accessibilityPerformPress(),
        reads == before
      else { throw Failure("Read the clipboard after the selection was submitted") }
    }
  }
#endif
