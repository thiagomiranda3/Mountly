#if DEBUG
  import AppKit
  import MountCore
  import UniformTypeIdentifiers

  /// AppKit accepts only a real drag when calling in a file promise. Use
  /// a private board for type negotiation, then exercise the delivery queue
  /// with a controlled producer. No system events or general clipboard access.
  @MainActor private final class TestFileProvider: NSObject, NSFilePromiseProviderDelegate {
    let name: String
    nonisolated let bytes: Data
    private(set) var requests = 0

    init(_ name: String) {
      self.name = name
      bytes = Data("Contents of \(name)".utf8)
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String)
      -> String
    {
      name
    }

    nonisolated func filePromiseProvider(
      _ provider: NSFilePromiseProvider, writePromiseTo url: URL,
      completionHandler: @escaping (Error?) -> Void
    ) {
      do {
        try write(to: url)
        completionHandler(nil)
      } catch { completionHandler(error) }
    }

    nonisolated private func write(to url: URL) throws {
      try bytes.write(to: url, options: .withoutOverwriting)
    }

    var provider: NSFilePromiseProvider {
      NSFilePromiseProvider(fileType: UTType.plainText.identifier, delegate: self)
    }

    func offer(extraName: Bool = false) -> PromiseOffer {
      PromiseOffer(
        names: { [name] in extraName ? [name, "unexpected"] : [name] },
        receive: {
          [self] destination, queue, read in
          requests += 1
          let file = destination.appending(path: name, directoryHint: .notDirectory)
          guard queue.maxConcurrentOperationCount == 2 else { return read(nil) }
          queue.addOperation {
            do {
              guard !Thread.isMainThread else { return read(nil) }
              try self.write(to: file)
              read(file)
            } catch { read(nil) }
          }
        })
    }
  }

  @MainActor enum PromiseDropProbe {
    static func sample(_ names: [String]) throws -> PromiseDrop {
      try PromiseDrop(offers: names.map { TestFileProvider($0).offer() })
    }

    static func stalled() throws -> PromiseDrop {
      try PromiseDrop(offers: [PromiseOffer(names: { [] }, receive: { _, _, _ in })])
    }

    static func refused() throws -> PromiseDrop {
      try PromiseDrop(offers: [
        PromiseOffer(names: { [] }, receive: { _, _, read in read(nil) })
      ])
    }

    static func checkTypes(_ layer: LocalDropSurface) throws {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      let first = TestFileProvider("Resumo.txt")
      let second = TestFileProvider("Rascunho.txt")
      guard board.writeObjects([first.provider]),
        layer.operation(.copy, board) == .copy,
        layer.operation(.move, board) == [], layer.operation(.link, board) == [],
        !layer.receive(.copy, board),
        let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self])
          as? [NSFilePromiseReceiver], receivers.count == 1,
        receivers[0].fileNames.isEmpty, receivers[0].fileTypes == [UTType.plainText.identifier]
      else { throw Failure("Promise negotiation on a private pasteboard failed") }

      board.clearContents()
      guard board.writeObjects([first.provider, second.provider]),
        layer.operation([.copy, .move], board) == (layer.singleFile ? [] : .copy)
      else { throw Failure("Wrong number of promises") }
      board.clearContents()
      let file = NSPasteboardItem()
      file.setString("file:///tmp/example", forType: .fileURL)
      guard board.writeObjects([first.provider, file]), layer.operation(.copy, board).isEmpty,
        !layer.receive(.copy, board), first.requests == 0, second.requests == 0
      else { throw Failure("Mixed pasteboard or unexpected delivery on hover") }
    }

    static func exerciseFailures() async throws {
      let source = TestFileProvider("Resumo.txt")
      let layer = LocalDropSurface(frame: .zero)
      let refused = try PromiseDrop(offers: [source.offer()])
      layer.acceptPromises = { _ in false }
      guard !layer.acceptDrop(refused), source.requests == 0 else {
        throw Failure("Rejected promise requested data")
      }
      let drop = try PromiseDrop(offers: [source.offer(extraName: true)])
      drop.start()
      drop.start()
      do {
        _ = try await drop.files()
        throw Failure("Accepted part of a legacy drag")
      } catch let error as Failure where error.message == PromiseInbox.incomplete.message {}
      guard source.requests == 1 else { throw Failure("Started a provider twice") }

      let delayed = try stalled()
      delayed.start()
      do {
        _ = try await delayed.files(timeout: .milliseconds(20))
        throw Failure("Timeout accepted partial results")
      } catch let error as Failure where error.message == PromiseInbox.incomplete.message {}

      let stopped = try stalled()
      stopped.start()
      let receive = Task { try await stopped.files() }
      await Task.yield()
      receive.cancel()
      do {
        _ = try await receive.value
        throw Failure("Cancellation accepted partial results")
      } catch is CancellationError {}
      print("PASS private file promises, refused, legacy multiple, timeout and cancellation")
    }
  }
#endif
