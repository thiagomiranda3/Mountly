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
        do {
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
        } catch {
          // A failed control file is a failed test. Still detach our
          // original mount so the failure does not orphan a test volume.
          Issue.record(error, "Could not verify a busy Finder volume")
          switch try await Mount.presence(point, owner: bridge) {
          case .absent: return
          case .replaced: throw error
          case .present: break
          }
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

    func waitForGestures(
      _ points: [URL], observe: (() throws -> Void)? = nil, peer: (() throws -> Void)? = nil
    ) async throws {
      let names = points.map(\.lastPathComponent)
      try Data(names.joined(separator: "\n").utf8).write(
        to: root.appending(path: "ready"), options: .atomic)
      let deadline = ContinuousClock.now.advanced(by: .seconds(900))
      var requested = false
      while !FileManager.default.fileExists(atPath: root.appending(path: "finish").path) {
        try observe?()
        if !requested, let peer,
          FileManager.default.fileExists(atPath: root.appending(path: "peer-request").path)
        {
          try peer()
          requested = true
          try Data().write(to: root.appending(path: "peer-ready"), options: .withoutOverwriting)
        }
        try #require(ContinuousClock.now < deadline, "Finder lab timed out")
        try await Task.sleep(for: .milliseconds(500))
      }
      try #require(peer == nil || requested)
    }

    private func sameFolderControl(_ point: URL) throws {
      for base in ["Colar", "Duplicar"] {
        let input = point.appending(component: base + ".bin")
        let copy = point.appending(component: base + " copy.bin")
        try FileManager.default.copyItem(at: input, to: copy)
      }
    }

    private func outboundControl(_ point: URL, kind: String, peer: URL, local: URL) throws {
      for (name, folder) in [("Export-" + kind, local), ("Switch-" + kind, peer)] {
        let file = name + ".bin"
        try FileManager.default.moveItem(
          at: point.appending(component: file), to: folder.appending(component: file))
        if folder == peer {
          try FileManager.default.copyItem(
            at: peer.appending(component: file), to: local.appending(component: file))
        }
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
      if options["MOUNTLY_GESTURE_EXTRA"] == "browse" {
        bucket.readOnly = true
        ssh.readOnly = true
        try await browseGestures(bucket, ssh, control: control)
        return
      }
      if options["MOUNTLY_GESTURE_EXTRA"] == "outbound" {
        // Exercise both normal policies on disposable profiles. S3 keeps
        // a recoverable original. SFTP must explicitly allow deletion.
        bucket.protectFinderDeletes = true
        ssh.protectFinderDeletes = false
      }
      if let action = options["MOUNTLY_GESTURE_EXTRA"],
        ["source-outage", "source-resume"].contains(action)
      {
        bucket.protectFinderDeletes = true
        // Detect a spurious unlink even on a server allowing deletes.
        ssh.protectFinderDeletes = false
        try await sourceOutageGestures(
          bucket, ssh, control: control, retry: action == "source-resume")
        return
      }
      if options["MOUNTLY_GESTURE_EXTRA"] == "move-errors" {
        bucket.protectFinderDeletes = true
        ssh.protectFinderDeletes = true
        try await moveErrorGestures(bucket, ssh, control: control)
        return
      }
      if options["MOUNTLY_GESTURE_EXTRA"] == "retry" {
        bucket.protectFinderDeletes = true
        try await retryGestures(bucket, control: control)
        return
      }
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
          let extra = options["MOUNTLY_GESTURE_EXTRA"]
          func sourceName() throws -> String {
            let name = try #require(options["MOUNTLY_GESTURE_SOURCE"])
            try #require(validComponent(name))
            return name
          }
          if control && extra == "same-folder" {
            try sameFolderControl(first)
            try sameFolderControl(second)
          } else if control && extra == "outbound" {
            let home = local.appending(path: "Volta", directoryHint: .isDirectory)
            try outboundControl(first, kind: "S3", peer: second, local: home)
            try outboundControl(second, kind: "SFTP", peer: first, local: home)
          } else if control && extra == "selection" {
            let a = first.appending(path: "Entrada", directoryHint: .isDirectory)
            let b = second.appending(path: "Entrada", directoryHint: .isDirectory)
            try await transfer(local.appending(path: "Origem", directoryHint: .isDirectory), to: a)
            try await transfer(a, to: b)
            try await transfer(b, to: local.appending(path: "Volta", directoryHint: .isDirectory))
          } else if control {
            let name = try sourceName()
            let remote = first.appending(component: name)
            let copy = second.appending(component: name)
            try files.copyItem(at: local.appending(component: name), to: remote)
            try files.copyItem(at: remote, to: copy)
            let returned = local.appending(path: "Volta").appending(component: name)
            try files.copyItem(at: copy, to: returned)
            if extra == "duplicate" {
              let duplicate = second.appending(path: "Duplicate.bin")
              try files.copyItem(at: copy, to: duplicate)
              try files.moveItem(at: duplicate, to: second.appending(path: "Revisado.bin"))
            }
          } else {
            try await waitForGestures([first, second])
          }
          if extra == nil || extra == "" || extra == "duplicate" {
            let name = try sourceName()
            try checkCreationDate(first.appending(path: "Controle-S3.txt"), "S3")
            try checkCreationDate(second.appending(path: "Controle-SFTP.txt"), "SFTP")
            try checkCreationDate(local.appending(path: "Volta").appending(component: name), "Mac")
          }
        }
      }
    }
  }
#endif
