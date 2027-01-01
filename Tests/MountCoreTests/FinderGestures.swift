#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// Only the explicit gesture lab can wait for a busy Finder window.
    /// Every retry targets the original bridge, never a new occupant.
    static func finishGestureVolume(_ point: URL, bridge: Bridge, kind: Provider) async throws {
      let options = ProcessInfo.processInfo.environment
      if options["MOUNTLY_GESTURE_BUSY"] == "1" {
        let label = kind.rawValue
        let handle = try FileHandle(
          forReadingFrom: point.appending(component: "Controle-" + label + ".txt"))
        defer { try? handle.close() }
        do {
          try await Mount.detach(point, owner: bridge)
          Issue.record("Expected an open file to hold the mount")
          return
        } catch let error as Mount.CommandFailure where error.started && error.code == 1 {
          try #require(try await Mount.presence(point, owner: bridge) == .present)
          let contents = try handle.readToEnd()
          try #require(contents == Data(label.utf8))
          print("PASS busy ejection kept the original file open", label)
        }
      }
      var waits = [1, 2, 4, 8, 15, 30].makeIterator()
      while true {
        do {
          try await Mount.detach(point, owner: bridge)
          return
        } catch let error as Mount.CommandFailure where error.started && error.code == 1 {
          guard options["MOUNTLY_GESTURE_CONTROL"] != "1", let delay = waits.next() else {
            throw error
          }
          print("Finder still busy", kind.rawValue, "wait", delay)
          try await Task.sleep(for: .seconds(delay))
          switch try await Mount.presence(point, owner: bridge) {
          case .absent: return
          case .replaced: throw error
          case .present: continue
          }
        }
      }
    }

    private func waitForGestures(_ points: [URL]) async throws {
      let names = points.map(\.lastPathComponent)
      try Data(names.joined(separator: "\n").utf8).write(
        to: root.appending(path: "ready"), options: .atomic)
      let deadline = ContinuousClock.now.advanced(by: .seconds(900))
      while !FileManager.default.fileExists(atPath: root.appending(path: "finish").path) {
        try #require(ContinuousClock.now < deadline, "Finder lab timed out")
        try await Task.sleep(for: .milliseconds(500))
      }
    }

    private func conflictControl(_ point: URL) throws {
      let files = FileManager.default
      let local = root.appending(path: "Volumes", directoryHint: .isDirectory)
      let source = local.appending(path: "Contrato.txt")
      let untouched = point.appending(path: "Cancelar/Contrato.txt")
      do {
        try files.copyItem(at: source, to: untouched)
        Issue.record("Unexpected overwrite in the cancellation control")
      } catch let error as CocoaError where error.code == .fileWriteFileExists {}
      try files.copyItem(at: source, to: point.appending(path: "Ambos/Contrato 2.txt"))
      let replace = point.appending(path: "Substituir/Contrato.txt")
      try files.removeItem(at: replace)
      try files.copyItem(at: source, to: replace)
      try files.moveItem(
        at: local.appending(path: "Mover.txt"), to: point.appending(path: "Mover.txt"))
    }

    /// Leave both mounts available to the same Finder window. All control
    /// signals live on the host, outside the folder used by the gestures.
    func exerciseGestures() async throws {
      let options = ProcessInfo.processInfo.environment
      let control = options["MOUNTLY_GESTURE_CONTROL"] == "1"
      var bucket = try profile(.s3, hidden: control, writable: true)
      var ssh = try profile(.sftp, hidden: control, writable: true)
      bucket.name = "S3-" + bucket.id.uuidString.prefix(8)
      ssh.name = "SFTP-" + ssh.id.uuidString.prefix(8)
      if options["MOUNTLY_GESTURE_EXTRA"] == "conflicts" {
        bucket.protectFinderDeletes = true
        try await mounted(bucket) { point, _ in
          if control { try conflictControl(point) } else { try await waitForGestures([point]) }
        }
        return
      }
      try await mounted(bucket) { first, _ in
        try await mounted(ssh) { second, _ in
          let local = root.appending(path: "Volumes")
          let files = FileManager.default
          if control && options["MOUNTLY_GESTURE_EXTRA"] == "selection" {
            let a = first.appending(path: "Entrada", directoryHint: .isDirectory)
            let b = second.appending(path: "Entrada", directoryHint: .isDirectory)
            try await transfer(local.appending(path: "Origem", directoryHint: .isDirectory), to: a)
            try await transfer(a, to: b)
            try await transfer(b, to: local.appending(path: "Volta", directoryHint: .isDirectory))
          } else if control {
            let name = try #require(options["MOUNTLY_GESTURE_SOURCE"])
            try #require(!name.isEmpty && name != "." && name != ".." && !name.contains("/"))
            let remote = first.appending(component: name)
            let copy = second.appending(component: name)
            try files.copyItem(at: local.appending(component: name), to: remote)
            try files.copyItem(at: remote, to: copy)
            try files.copyItem(
              at: copy, to: local.appending(path: "Volta").appending(component: name))
            if options["MOUNTLY_GESTURE_EXTRA"] == "duplicate" {
              let duplicate = second.appending(path: "Duplicate.bin")
              try files.copyItem(at: copy, to: duplicate)
              try files.moveItem(at: duplicate, to: second.appending(path: "Revisado.bin"))
            }
          } else {
            try await waitForGestures([first, second])
          }
        }
      }
    }
  }
#endif
