#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  import UniformTypeIdentifiers

  @testable import MountCore

  /// The app offering an attachment may not have a file URL at drag time.
  /// Materialize through Foundation, then copy while the callback owns the
  /// temporary URL. This never publishes to the user's pasteboard.
  private enum FinderAttachment: Sendable {
    case file(URL)
    case generated
    case cancelled

    func deliver(_ name: String, into folder: URL) async throws {
      let type = UTType.data.identifier
      let provider = NSItemProvider()
      provider.suggestedName = name
      let calls = Mutex(0)
      switch self {
      case .file(let input):
        provider.registerFileRepresentation(
          forTypeIdentifier: type, fileOptions: [], visibility: .all
        ) { ready in
          calls.withLock { $0 += 1 }
          ready(input, true, nil)
          return nil
        }
      case .generated, .cancelled:
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { ready in
          calls.withLock { $0 += 1 }
          if case .cancelled = self {
            ready(nil, CocoaError(.userCancelled))
          } else {
            ready(Data("Exportação sob demanda\n".utf8), nil)
          }
          return nil
        }
      }
      defer { withExtendedLifetime(provider) {} }
      let filename = try #require(provider.suggestedName)
      try #require(filename == name && calls.withLock { $0 } == 0)
      let output = folder.appending(path: filename, directoryHint: .notDirectory)
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
          do {
            if let error { throw error }
            guard let url, url.isFileURL, calls.withLock({ $0 }) == 1 else {
              throw CocoaError(.fileReadUnknown)
            }
            try FileManager.default.copyItem(at: url, to: output)
            done.resume()
          } catch { done.resume(throwing: error) }
        }
      }
    }
  }

  extension FinderRoundTrip {
    func exerciseAttachments() async throws {
      let names = ["Áudio + 50% #1.bin", "Vazio.bin"]
      let generated = "Gráfico 📈.bin"
      for kind in fixtureProviders {
        let input = root.appending(path: "Input")
        let output = root.appending(path: "Download-" + kind.rawValue)
        let p = try profile(kind, hidden: true, writable: true)
        try await mounted(p) { point, _ in
          for name in names {
            try await FinderAttachment.file(input.appending(path: name)).deliver(name, into: point)
          }
          try await FinderAttachment.generated.deliver(generated, into: point)
          do {
            try await FinderAttachment.cancelled.deliver("Cancelado.bin", into: point)
            Issue.record("Expected the provider to cancel on \(kind.rawValue)")
          } catch {
            let failure = error as NSError
            let reason = (failure.userInfo[NSUnderlyingErrorKey] as? NSError) ?? failure
            try #require(
              reason.domain == NSCocoaErrorDomain
                && reason.code == CocoaError.userCancelled.rawValue)
          }
          do {
            try await FinderAttachment.generated.deliver("Occupied.bin", into: point)
            Issue.record("Expected a conflict on \(kind.rawValue)")
          } catch let error as CocoaError {
            try #require(error.code == .fileWriteFileExists)
          }
        }
        let readOnly = try profile(kind, hidden: true, writable: false)
        try await mounted(readOnly) { point, _ in
          let expected = names + [generated, "Occupied.bin"]
          let shown = try FileManager.default.contentsOfDirectory(atPath: point.path)
          try #require(shown.sorted() == expected.sorted())
          for name in expected {
            try await FinderAttachment.file(point.appending(path: name)).deliver(name, into: output)
          }
        }
        print(
          "PASS NSItemProvider", kind.rawValue,
          "lazy data, local files, cancellation, collision, read-only return")
      }
    }
  }
#endif
