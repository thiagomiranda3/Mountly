#if DEBUG
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    func exerciseOccupied() async throws {
      let sample = Data("The incoming version, a new text.\n".utf8)
      let before = Data("Previous remote version\n".utf8)
      let item = root.appending(path: "Contrato.txt", directoryHint: .notDirectory)
      try sample.write(to: item, options: .withoutOverwriting)
      let native = await FinderCommands.enabled
      let unopened = ProcessInfo.processInfo.environment["MOUNTLY_FINDER_UNOPENED"] == "1"
      for kind in fixtureProviders {
        var p = try profile(kind, hidden: true, writable: true)
        p.protectFinderDeletes = true
        let events = Mutex<[String]>([])
        let observe: @Sendable (UploadEvent) -> Void = { event in
          let outcome: String
          switch event.stage {
          case .retained(let saved) where S3Trash.original(saved) == item.lastPathComponent:
            outcome = "retained"
          case .deletionBlocked: outcome = "blocked"
          case .retentionReview(let message), .retentionFailed(let message), .failed(let message),
            .refused(let message),
            .moveFailed(let message), .s3DeletionFailed(let message):
            outcome = "failed: " + message
          case .retained: outcome = "wrong name"
          default: return
          }
          events.withLock { $0.append(outcome) }
        }
        try await mounted(p, observe: observe) { point, _ in
          let occupied = point.appending(path: item.lastPathComponent, directoryHint: .notDirectory)
          if !unopened { try #require(try Data(contentsOf: occupied) == before) }
          if native {
            let refused = try await FinderCommands.copyOnConflict(
              item, to: point, replacing: false, under: root)
            try #require(refused != 0)
            try #require(events.withLock { $0.isEmpty })
            if !unopened { try #require(try Data(contentsOf: occupied) == before) }
            try #require(try Data(contentsOf: item) == sample)
            let replaced = try await FinderCommands.copyOnConflict(
              item, to: point, replacing: true, under: root)
            try #require((replaced == 0) == kind.web)
          } else {
            do {
              try FileManager.default.copyItem(at: item, to: occupied)
              Issue.record("FileManager must refuse a preexisting destination")
            } catch let error as CocoaError where error.code == .fileWriteFileExists {}
          }
          let expected = native && kind.web ? sample : before
          try #require(try Data(contentsOf: occupied) == expected)
          try #require(try Data(contentsOf: item) == sample)
        }
        let observed = events.withLock { $0 }
        try #require(observed == (native ? [kind.web ? "retained" : "blocked"] : []))
        try #require(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
        print("PASS Finder name conflict", kind.rawValue, observed)
      }
    }

    private func duplicateDocument(_ source: URL, number: Int) async throws -> URL {
      if await FinderCommands.enabled {
        return try await FinderCommands.duplicate(source, under: root)
      }
      let result = source.deletingLastPathComponent().appending(
        path: "Cópia \(number).txt", directoryHint: .notDirectory)
      try FileManager.default.copyItem(at: source, to: result)
      return result
    }

    func renameFinderItem(_ file: URL, name: String) async throws -> URL {
      if await FinderCommands.enabled {
        return try await FinderCommands.rename(file, to: name, under: root)
      }
      let result = file.deletingLastPathComponent().appending(
        path: name, directoryHint: file.hasDirectoryPath ? .isDirectory : .notDirectory)
      try FileManager.default.moveItem(at: file, to: result)
      return result
    }

    @discardableResult func moveFinderItem(_ file: URL, into folder: URL) async throws -> URL {
      let result = folder.appending(
        path: file.lastPathComponent,
        directoryHint: file.hasDirectoryPath ? .isDirectory : .notDirectory)
      if await FinderCommands.enabled {
        try await FinderCommands.move(file, to: folder, under: root)
      } else {
        try FileManager.default.moveItem(at: file, to: result)
      }
      return result
    }

    /// Exercise a localized Keep Both name and two successive operations
    /// on that very name before webdavfs_agent drops its directory cache.
    func exerciseActions() async throws {
      for kind in fixtureProviders {
        var p = try profile(kind, hidden: true, writable: true)
        p.protectFinderDeletes = true
        let body = Data(("A copy from " + kind.rawValue + "\n").utf8)
        try await mounted(p) { point, _ in
          let source = point.appending(
            path: "Trabalho/Relatório + #1.txt", directoryHint: .notDirectory)
          let archive = point.appending(path: "Arquivo", directoryHint: .isDirectory)
          let first = try await duplicateDocument(source, number: 1)
          let second = try await duplicateDocument(source, number: 2)
          try #require(first != second && first != source && second != source)
          for item in [source, first, second] {
            try #require(try Data(contentsOf: item) == body)
          }
          let named = try await renameFinderItem(first, name: "Relatório d'hoje \"2\".txt")
          try #require(try Data(contentsOf: named) == body)
          let moved = try await moveFinderItem(named, into: archive)
          try #require(try Data(contentsOf: moved) == body)
          let other = try await renameFinderItem(second, name: "Outra cópia.txt")
          try #require(try Data(contentsOf: other) == body)
          try #require(try Data(contentsOf: source) == body)
          print("PASS Finder duplicate twice, rename and move", kind.rawValue)
        }
        try #require(try !Journal.hasPending(p.id, base: root.appending(path: "journal")))
      }
    }
  }
#endif
