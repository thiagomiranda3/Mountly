import AppKit
import MountCore
import SwiftUI

/// A drag is a request for review. Never claim a move or ask the
/// source to remove an original, even when the user holds Command.
@MainActor final class LocalDropSurface: NSView {
  var singleFile = false
  var ready: (() -> Bool)?
  var accept: (([URL]) -> Bool)?
  var acceptPromises: ((PromiseDrop) -> Bool)?
  var reject: (() -> Void)?
  var highlight: ((Bool) -> Void)?
  private var hovering = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL] + PromiseDrop.types)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(L("Colar do Finder"))
    toolTip = L("Colar do Finder") + " (⌘V)"
  }
  required init?(coder: NSCoder) { nil }

  #if DEBUG
    /// Only the tests inject a named pasteboard. There are no observers
    /// of the system pasteboard, even while a window is open.
    var testPasteboard: (() -> NSPasteboard)?
  #endif

  private var canPaste: Bool {
    guard accept != nil, ready?() != false, let window, !isHiddenOrHasHiddenAncestor,
      window.attachedSheet == nil, !(window.firstResponder is NSText),
      !(window.firstResponder is NSTextField)
    else { return false }
    return true
  }

  /// Let the Mac dispatch the command through this window. Editing
  /// controls, sheets and any other app keep their normal shortcuts.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "v",
      event.modifierFlags.intersection([.command, .shift, .control, .option, .function])
        == .command,
      canPaste
    else { return super.performKeyEquivalent(with: event) }
    if !event.isARepeat { pasteSelection(nil) }
    return true
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard canPaste else { return super.menu(for: event) }
    let menu = NSMenu()
    let item = menu.addItem(
      withTitle: L("Colar do Finder"), action: #selector(pasteSelection(_:)), keyEquivalent: "v")
    item.target = self
    return menu
  }

  @objc private func pasteSelection(_ sender: Any?) {
    guard canPaste else { return }
    #if DEBUG
      if let testPasteboard {
        _ = readSelection(testPasteboard())
        return
      }
    #endif
    _ = readSelection(.general)
  }

  override func accessibilityPerformPress() -> Bool {
    guard canPaste else { return false }
    pasteSelection(nil)
    return true
  }

  private func mark(_ active: Bool) {
    if hovering != active {
      hovering = active
      highlight?(active)
    }
  }

  func operation(_ allowed: NSDragOperation, _ board: NSPasteboard) -> NSDragOperation {
    guard ready?() != false, allowed.contains(.copy) else { return [] }
    if board.availableType(from: [.fileURL]) != nil {
      guard accept != nil, let items = board.pasteboardItems,
        (1...(singleFile ? 1 : LocalTransferSelection.limit)).contains(items.count),
        items.allSatisfy({ $0.types.contains(.fileURL) })
      else { return [] }
      return .copy
    }
    guard acceptPromises != nil, PromiseDrop.count(on: board, single: singleFile) != nil
    else { return [] }
    return .copy
  }

  private func check(_ sender: any NSDraggingInfo) -> NSDragOperation {
    let result = operation(sender.draggingSourceOperationMask, sender.draggingPasteboard)
    mark(!result.isEmpty)
    return result
  }
  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { check(sender) }
  override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { check(sender) }
  override func draggingExited(_ sender: (any NSDraggingInfo)?) { mark(false) }
  override func draggingEnded(_ sender: any NSDraggingInfo) { mark(false) }
  override func wantsPeriodicDraggingUpdates() -> Bool { false }
  override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    check(sender) == .copy
  }
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    mark(false)
    let board = sender.draggingPasteboard
    guard operation(sender.draggingSourceOperationMask, board) == .copy else { return false }
    if board.availableType(from: [.fileURL]) != nil { return readSelection(board) }
    do {
      return acceptDrop(try PromiseDrop(drag: sender, view: self, single: singleFile))
    } catch {
      reject?()
      return false
    }
  }

  func acceptDrop(_ drop: PromiseDrop) -> Bool {
    guard ready?() != false, !singleFile || drop.count == 1, acceptPromises?(drop) == true
    else { return false }
    drop.start()
    return true
  }

  func receive(_ allowed: NSDragOperation, _ board: NSPasteboard) -> Bool {
    mark(false)
    guard operation(allowed, board) == .copy, board.availableType(from: [.fileURL]) != nil
    else { return false }
    return readSelection(board)
  }

  private func readSelection(_ board: NSPasteboard) -> Bool {
    guard let accept else { return false }
    do {
      let urls = try FinderSelection.input(board)
      guard !singleFile || urls.count == 1 else { throw LocalTransferSelection.invalid }
      _ = try LocalTransferSelection.parent(of: urls)
      guard ready?() != false else { return false }
      return accept(urls)
    } catch {
      reject?()
      return false
    }
  }
}

struct PasteHint: View {
  var body: some View {
    Text(verbatim: "⌘V")
      .font(.callout.weight(.medium)).foregroundStyle(.secondary)
      .padding(.horizontal, 6).padding(.vertical, 3)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
      .fixedSize().accessibilityHidden(true)
  }
}

struct DropArea: NSViewRepresentable {
  @Binding var targeted: Bool
  var singleFile = false
  let ready: () -> Bool
  let accept: ([URL]) -> Bool
  let acceptPromises: (PromiseDrop) -> Bool
  let reject: () -> Void

  func makeNSView(context: Context) -> LocalDropSurface { LocalDropSurface(frame: .zero) }
  func updateNSView(_ view: LocalDropSurface, context: Context) {
    view.singleFile = singleFile
    view.ready = ready
    view.accept = accept
    view.acceptPromises = acceptPromises
    view.reject = reject
    view.highlight = { targeted = $0 }
  }
}

extension Manager {
  func showLocalDrop(id: UUID, bridge: Bridge, directory: String) {
    do {
      let origin = try MountedOrigin(self, id: id)
      guard origin.bridge === bridge, !bridge.isLocal else {
        throw Failure(L("Monte o volume primeiro."))
      }
      presentPreview(
        TransferPreviewWindow(
          self,
          content: LocalDropView(
            model: self, origin: origin, storage: bridge.storage, directory: directory)))
    } catch { alert = error.localizedDescription }
  }

  func localSelection(
    _ urls: [URL], on origin: MountedOrigin, promises: PromisedSelection? = nil
  ) async throws
    -> LocalTransferSelection
  {
    try origin.requireMounted(self)
    let parent = try LocalTransferSelection.parent(of: urls)
    let folder = try await inspectCopyFolder(parent)
    try origin.requireMounted(self)
    let selection = try await LocalTransferSelection.capture(urls, in: folder, promises: promises)
    try origin.requireMounted(self)
    return selection
  }
}

/// A menu-bar window closes when Finder becomes active. Keep this
/// destination in the independent review window until it is dismissed.
struct LocalDropView: View {
  let model: Manager
  let origin: MountedOrigin
  let storage: Storage
  let directory: String

  private struct Input {
    let id = UUID()
    let files: [URL]?
    let drop: PromiseDrop?
  }
  @State private var request: Input?
  @State private var selected: LocalTransferSelection?
  @State private var issue: String?
  @State private var targeted = false

  private var destination: ComparisonFolder { .remote(storage, directory) }
  private var canUpload: Bool {
    storage.profile.kind == .s3 && storage.profile.canWrite && !storage.profile.usesLocalDisk
  }

  private func load(_ input: Input) async {
    defer { if request?.id == input.id { request = nil } }
    do {
      let urls: [URL]
      let promises = try await input.drop?.files()
      try Task.checkCancellation()
      guard input.id == request?.id else { return }
      if let files = promises?.urls ?? input.files {
        urls = files
      } else {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.message = L("Até 256 itens de uma mesma pasta local.")
        guard try await model.chooseURL(panel, on: origin) != nil else { return }
        urls = panel.urls
      }
      let files = try await model.localSelection(urls, on: origin, promises: promises)
      try Task.checkCancellation()
      if input.id == request?.id { selected = files }
    } catch {
      if !Task.isCancelled && request?.id == input.id { issue = error.localizedDescription }
    }
  }

  @discardableResult private func choose(_ urls: [URL]?, drop: PromiseDrop? = nil) -> Bool {
    guard request == nil, selected == nil, !model.updates.staging else { return false }
    do {
      try origin.requireMounted(model)
    } catch {
      issue = error.localizedDescription
      return false
    }
    issue = nil
    targeted = false
    request = Input(files: urls, drop: drop)
    return true
  }

  var body: some View {
    if let selected {
      TransferPreviewView(
        model: model, left: .local(selected.folder), right: destination,
        selection: selected, mount: origin, reselect: { self.selected = nil })
    } else {
      VStack(spacing: 16) {
        Label(destination.label, systemImage: "externaldrive")
          .font(.headline).lineLimit(1).truncationMode(.middle).help(destination.label)
        VStack(spacing: 12) {
          if request == nil {
            Image(systemName: "doc.on.doc").font(.largeTitle).foregroundStyle(Color.accentColor)
            Text(L("Arraste arquivos, pastas ou anexos")).font(.title2.weight(.medium))
            Text(L("Ou cole até 256 itens de uma pasta do Finder.")).foregroundStyle(.secondary)
            PasteHint()
          } else {
            ProgressView().controlSize(.small)
            Text(request?.drop == nil ? L("Conferindo seleção…") : L("Recebendo anexos…"))
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
          Color.accentColor.opacity(targeted ? 0.12 : 0.035), in: RoundedRectangle(cornerRadius: 16)
        )
        .overlay {
          RoundedRectangle(cornerRadius: 16).strokeBorder(
            Color.accentColor.opacity(targeted ? 1 : 0.45),
            style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
          if request == nil {
            DropArea(
              targeted: $targeted, ready: { request == nil && selected == nil },
              accept: { choose($0) }, acceptPromises: { choose(nil, drop: $0) }
            ) {
              issue = LocalTransferSelection.invalid.localizedDescription
            }
          }
        }
        if request?.drop != nil {
          Button(L("Cancelar")) { request = nil }
            .controlSize(.large).keyboardShortcut(.cancelAction)
        } else {
          Button(L("Escolher itens…")) { choose(nil) }
            .controlSize(.large).disabled(request != nil)
        }
        if let issue {
          Text(issue).foregroundStyle(.orange).lineLimit(3).help(issue)
        }
        Label(
          canUpload
            ? L(
              "A simulação preserva os originais. Só os itens novos podem ser enviados, após confirmação."
            )
            : L("Esta simulação só consulta as listagens. Nenhum arquivo será alterado."),
          systemImage: "info.circle"
        ).font(.callout).foregroundStyle(.secondary)
      }
      .multilineTextAlignment(.center)
      .padding(30)
      .frame(minWidth: 640, minHeight: 430)
      .background(Color(nsColor: .windowBackgroundColor))
      .task(id: request?.id) { if let request { await load(request) } }
    }
  }
}
