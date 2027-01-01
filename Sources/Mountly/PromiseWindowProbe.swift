#if DEBUG
  import AppKit
  import MountCore

  /// Run only from scripts/promise-window.sh. The two panes can belong to
  /// the same app or independent processes. No mouse events are synthesized
  /// and neither process needs the general pasteboard or a user account.
  @MainActor private final class AttachmentSource: NSView, NSDraggingSource {
    let files: [TestFileProvider]
    let didEnd: (Bool) -> Void
    private var providers = [NSFilePromiseProvider]()

    init(_ frame: NSRect, files: [TestFileProvider], didEnd: @escaping (Bool) -> Void) {
      self.files = files
      self.didEnd = didEnd
      super.init(frame: frame)
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityLabel("Arraste daqui")
    }

    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      guard providers.isEmpty else { return }
      providers = files.map(\.provider)
      let cursor = convert(event.locationInWindow, from: nil)
      let items = providers.map { provider in
        let item = NSDraggingItem(pasteboardWriter: provider)
        let icon = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        item.setDraggingFrame(
          NSRect(x: cursor.x - 12, y: cursor.y - 16, width: 24, height: 32), contents: icon)
        return item
      }
      let session = beginDraggingSession(with: items, event: event, source: self)
      session.draggingFormation = .stack
      print("DRAG AppKit started", items.count)
    }

    func draggingSession(
      _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    )
      -> NSDragOperation
    { .copy }

    func draggingSession(
      _ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation
    ) {
      print("DRAG End", NSStringFromPoint(point), operation.rawValue)
      didEnd(operation == .copy)
    }
  }

  @MainActor final class PromiseWindowProbe: NSObject, NSWindowDelegate {
    private enum Event: Sendable {
      case copied, verified
      case failed(String)
    }
    private let window = NSWindow(
      contentRect: .init(x: 0, y: 0, width: 566, height: 210),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let events = AsyncStream<Event>.makeStream()
    private var waiting = false

    func windowWillClose(_ notification: Notification) {
      events.continuation.yield(.failed("Closed"))
    }

    private func label(_ string: String, _ frame: NSRect, _ color: NSColor) {
      let text = NSTextField(labelWithString: string)
      text.font = .systemFont(ofSize: 15, weight: .medium)
      text.alignment = .center
      text.textColor = color
      text.frame = frame
      window.contentView?.addSubview(text)
    }

    private func prepare(_ mode: String) {
      let receiver = mode == "receiver"
      let single = mode == "one"
      let names = single ? ["Entrega.txt"] : ["São Paulo.txt", "Planos 📎.txt"]
      let samples = names.map { TestFileProvider($0) }
      let stream = events.continuation
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.title = "Mountly · Teste de anexos"
      window.isRestorable = false
      window.collectionBehavior = [.transient, .ignoresCycle]
      window.center()
      label(
        "Teste local  ·  \(names.count) \(single ? "arquivo" : "arquivos")  ·  Sem envio",
        NSRect(x: 15, y: 159, width: 536, height: 25), .secondaryLabelColor)
      let left = NSRect(x: 24, y: 30, width: 230, height: 112)
      var right = NSRect(x: 312, y: 30, width: 230, height: 112)
      if receiver {
        // Cover the second pane of the source window. The source process
        // has no registered drop target in this mode.
        let frame = window.convertToScreen(right)
        window.styleMask = [.borderless]
        window.level = .floating
        window.hasShadow = false
        window.setFrame(frame, display: false)
        right.origin = .zero
      }
      if !receiver {
        label("Arraste daqui", left.insetBy(dx: 0, dy: 44), .controlAccentColor)
      }
      label("→", NSRect(x: 255, y: 74, width: 55, height: 24), .secondaryLabelColor)
      label("Solte aqui", right.insetBy(dx: 0, dy: 44), .labelColor)
      let source = AttachmentSource(left, files: samples) { copied in
        stream.yield(copied ? .copied : .failed("Drag did not finish as a copy"))
      }
      let surface = LocalDropSurface(frame: right)
      surface.singleFile = single
      surface.setAccessibilityLabel("Solte aqui")
      var panes = [NSView]()
      if !receiver { panes.append(source) }
      if mode != "cross" { panes.append(surface) }
      for view in panes {
        view.wantsLayer = true
        view.layer?.cornerRadius = 14
        view.layer?.borderWidth = 1.5
        view.layer?.borderColor = NSColor.controlAccentColor.cgColor
        window.contentView?.addSubview(view)
      }
      surface.highlight = { [weak surface] hovered in
        print("DRAG Hover", hovered)
        surface?.layer?.backgroundColor =
          NSColor.controlAccentColor.withAlphaComponent(hovered ? 0.2 : 0).cgColor
      }
      surface.ready = { [weak self] in self?.waiting == false }
      surface.reject = { stream.yield(.failed("Drag representations rejected")) }
      surface.acceptPromises = { [weak self] drop in
        guard let self, !waiting, drop.count == samples.count else { return false }
        waiting = true
        Task {
          do {
            let result = try await drop.files(timeout: .seconds(10))
            guard result.urls.map(\.lastPathComponent) == names else {
              throw PromiseInbox.incomplete
            }
            let parent = try LocalTransferSelection.parent(of: result.urls)
            let selection = try await LocalTransferSelection.capture(
              result.urls, in: LocalCopyFolder.inspect(parent), promises: result)
            guard selection.count == names.count else { throw PromiseInbox.incomplete }
            for (file, sample) in zip(result.urls, samples) {
              guard try Data(contentsOf: file) == sample.bytes else {
                throw PromiseInbox.incomplete
              }
            }
            if single, let file = result.urls.first, let sample = samples.first {
              for service in [CloudCopySource.Service.dropbox, .oneDrive, .googleDrive] {
                let review = try await CloudCopySource.select(file, for: service, promises: result)
                guard review.name == sample.name, review.size == Int64(sample.bytes.count) else {
                  throw PromiseInbox.incomplete
                }
              }
            }
            stream.yield(.verified)
          } catch {
            stream.yield(.failed(error.localizedDescription))
          }
        }
        return true
      }
      window.orderFrontRegardless()
      print("DRAG target", mode, NSStringFromRect(window.convertToScreen(right)))
    }

    func run(_ mode: String) async throws {
      guard ["one", "two", "cross", "receiver"].contains(mode),
        Bundle.main.bundleIdentifier == "io.github.thiagomiranda3.Mountly.Tests.PromiseLab"
      else { throw Failure("Invalid promise test bundle") }
      prepare(mode)
      print("READY AppKit promise window", mode, getpid())
      let peer: Process?
      if mode == "cross" {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--smoke-test"]
        var environment = ProcessInfo.processInfo.environment
        environment["MOUNTLY_PROMISE_WINDOW"] = "receiver"
        process.environment = environment
        process.terminationHandler = { [events] task in
          events.continuation.yield(
            task.terminationStatus == 0
              ? .verified : .failed("Other process did not verify the attachments"))
        }
        try process.run()
        peer = process
      } else {
        peer = nil
      }
      let timeout = Task { [events] in
        try await Task.sleep(for: .seconds(150))
        events.continuation.yield(.failed("Timeout waiting for a drag"))
      }
      defer {
        timeout.cancel()
        if let peer, peer.isRunning { peer.terminate() }
        events.continuation.finish()
        window.close()
      }
      var copied = mode == "receiver"
      var verified = false
      for await event in events.stream {
        switch event {
        case .copied: copied = true
        case .verified: verified = true
        case .failed(let reason): throw Failure(reason)
        }
        if copied && verified {
          print(
            "PASS AppKit NSFilePromiseProvider to NSFilePromiseReceiver", mode,
            "names, bytes, copy operation")
          return
        }
      }
      throw CancellationError()
    }
  }
#endif
