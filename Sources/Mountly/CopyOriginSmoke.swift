#if DEBUG
  import Foundation
  import MountCore

  private enum DuringInspection: CaseIterable { case reset, busy, cancel, replacement, remount }

  /// Block the actual attribute lookup in a fixture directory while the
  /// main actor completes independent work. No sleep or polling is needed.
  @MainActor func exerciseCopyInspection(_ model: Manager, id: UUID, other: UUID, root: URL)
    async throws
  {
    let fm = FileManager.default
    let path = "Leia-me.txt"
    guard let item = model.profiles.first(where: { $0.id == id }) else {
      throw Failure("Missing test volume")
    }
    guard let point = model.mounts[other] else { throw Failure("Missing second mount") }
    for folder in [point, point.appendingPathComponent("Exemplos", isDirectory: true)] {
      do {
        try await model.inspectCopyFolder(folder)
        throw Failure("Accepted another Mountly volume")
      } catch let reason as Failure
        where reason.message == L("Escolha uma pasta fora dos volumes do Mountly.")
      {}
    }
    for change in DuringInspection.allCases {
      let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
      let dest = folder.appendingPathComponent(path, isDirectory: false)
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      let origin = try CopyOrigin(model, id: id)
      let gate = DispatchSemaphore(value: 0)
      let (started, signal) = AsyncStream<Void>.makeStream()
      let attempt = Task {
        defer { signal.finish() }
        try await LocalCopyFolder.$inspecting.withValue({
          signal.yield()
          guard !Thread.isMainThread, gate.wait(timeout: .now() + 15) == .success else {
            throw Failure("Destination inspection blocked the main actor or timed out")
          }
        }) {
          if change == .replacement || change == .busy {
            try await model.startCopy(origin, path: path, dest: dest, fromPicker: true)
          } else {
            _ = try await model.shortcutCopy(id, source: path, directory: folder)
          }
        }
      }
      defer {
        attempt.cancel()
        gate.signal()
      }
      var reached = false
      for await _ in started {
        reached = true
        break
      }
      guard reached, model.copies[id] == nil, model.working[id] == nil else {
        throw Failure("Waiting for a destination reserved the transfer slot")
      }
      let competing = DownloadControl()
      defer {
        if model.secondaryCopies[id]?.control === competing { model.secondaryCopies[id] = nil }
      }
      switch change {
      case .reset:
        let independent = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: independent, withIntermediateDirectories: false)
        guard await model.shortcutStatus(other) == L("Montado") else {
          throw Failure("Other volume unavailable during inspection")
        }
        let result = try await model.shortcutCopy(other, source: path, directory: independent)
        guard try Data(contentsOf: result) == Data(contentsOf: root.appendingPathComponent(path))
        else {
          throw Failure("Independent copy changed")
        }
        origin.bridge.storage.resetSession()
      case .busy:
        model.secondaryCopies[id] = CopyJob(id: id, path: "other", control: competing)
      case .cancel:
        attempt.cancel()
      case .replacement:
        try fm.moveItem(at: folder, to: root.appendingPathComponent(UUID().uuidString))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      case .remount:
        try await model.shortcutEject(id)
        try await model.mountFromShortcut(item)
        guard let new = model.bridges[id], new !== origin.bridge else {
          throw Failure("Expected a new mount with the same profile")
        }
      }
      gate.signal()
      do {
        try await attempt.value
        throw Failure("Started a copy with an obsolete destination")
      } catch is CancellationError where change == .cancel {
      } catch let reason as Failure where change == .busy && reason.message == L("Volume ocupado.")
      {
        guard model.secondaryCopies[id]?.control === competing else {
          throw Failure("Overwrote the other copy")
        }
      } catch let reason as Failure
        where change != .cancel && change != .busy && reason.status == 412
      {}
      guard model.copies[id] == nil, try fm.contentsOfDirectory(atPath: folder.path).isEmpty else {
        throw Failure("Stale destination received a file")
      }
    }
    print("PASS held destination, independent copy, reset, busy, cancel, replacement and remount")
  }
#endif
