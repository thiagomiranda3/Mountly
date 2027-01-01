import Foundation
import Testing

@testable import MountCore

#if DEBUG
  extension ContainerPeer {
    private static let largeCount = (4 << 20) + 137

    private func useDisk(
      _ bridge: Bridge, editing: Bool, interruptAfterEjection: Bool = false,
      run: (URL) async throws -> Void
    ) async throws {
      let marker = base.appendingPathComponent("mount.in-progress")
      try Data().write(to: marker, options: .withoutOverwriting)
      let point = try await Mount.attach(bridge, base: base.appending(path: "Volumes"))
      func eject(interrupt: Bool = false) async throws {
        try await Mount.ejectImage(point, owner: bridge)
        try #require(try !MountTable.contains(point))
        if interrupt {
          // The system ejected successfully. End this process with the
          // original writing receipt and empty mount directory in place.
          // The next client must not trust the previous closed proof.
          try #require(bridge.edits != nil)
          bridge.stop()
        } else {
          try await bridge.edits?.sealAfterEjection(point)
          bridge.finishUnmount()
        }
        try FileManager.default.removeItem(at: marker)
      }
      do {
        try point.path.write(to: marker, atomically: true, encoding: .utf8)
        let props = try point.resourceValues(forKeys: [
          .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsEjectableKey,
        ])
        try #require(props.volumeIsLocal == true)
        try #require(props.volumeIsEjectable == true)
        try #require(props.volumeIsReadOnly == !editing)
        if ProcessInfo.processInfo.environment["MOUNTLY_DOCKER_WIDE"] == "1" {
          try #require(bridge.image?.isHFS == true && bridge.image?.container == nil)
          let names = try FileManager.default.contentsOfDirectory(atPath: point.path)
          let expected = Set(
            (0..<128).map {
              String(format: "wide-%03d-", $0) + String(repeating: "x", count: 180) + ".txt"
            })
          let entries = names.filter { $0.hasPrefix("wide-") }
          try #require(entries.count == expected.count && Set(entries) == expected)
          print("PASS mounted HFSX root", entries.count, editing ? "editable" : "read only")
        }
        try await run(point)
      } catch {
        try await eject()
        throw error
      }
      try await eject(interrupt: interruptAfterEjection)
    }

    func mountedWorkflow(reopen: Bool, interrupted: Bool) async throws {
      let fm = FileManager.default
      let copy = "Ação 1.bin"
      let output = base.appendingPathComponent("saved.bin")
      let large = Data((0..<Self.largeCount).map { UInt8(truncatingIfNeeded: $0) })
      let retained = base.appendingPathComponent("conflict-name")
      var writable = profile
      writable.id = try #require(UUID(uuidString: profile.root))
      writable.name = "MountlyLab-" + String(profile.root.prefix(8))
      writable.localDisk = true
      writable.hideLocalDisk = true
      writable.localEdits = true
      writable.autoUpload = false
      if writable.kind.usesFTP { writable.exclusiveFTPWriter = true }

      if !reopen {
        var reader = writable
        reader.readOnly = true
        reader.localEdits = false
        let volume = try await Bridge.local(Storage(Account(reader, secret: "test-only")))
        try await useDisk(volume, editing: false) { point in
          try fm.copyItem(at: point.appendingPathComponent(copy), to: output)
          try #require(try Data(contentsOf: output) == large)
        }
        // Do not hide an OS-assigned quarantine timestamp change by
        // attaching both disks within the same wall-clock second.
        try await Task.sleep(for: .milliseconds(1100))
      }

      let client = try Storage(Account(writable, secret: "test-only"))
      let bridge = try await Bridge.editing(
        client, base: base.appendingPathComponent("disks"),
        journals: base.appendingPathComponent("journals"))
      let edits = try #require(bridge.edits)
      if reopen && interrupted {
        try #require(edits.drafts.needsReview)
        await #expect(throws: Failure.self) { try await edits.requireClosedForExpansion() }
      }
      try await useDisk(bridge, editing: true, interruptAfterEjection: interrupted && !reopen) {
        point in
        let item = point.appendingPathComponent(path)
        let submitted = point.appendingPathComponent("sent.bin")
        let source = point.appendingPathComponent(copy)
        if !reopen {
          print("Mounted step", "local originals")
          try await edits.prepareOffline(control: DownloadControl()) { _, _ in }
          try #require(try Data(contentsOf: item) == original)
          print("Mounted step", "new local file")
          try fm.copyItem(at: output, to: submitted)
          try AttributeFixture.attach(submitted)
          try AttributeFixture.verify(submitted)
          print("Mounted step", "review sent.bin")
          let send = try #require(
            try await edits.review(only: "sent.bin", compareContent: true).first)
          print("Mounted step", "upload sent.bin")
          try await edits.publish(send)
          print("Mounted step", "edit")
          try local.write(to: item, options: .atomic)
          let proposed = try #require(
            try await edits.review(only: path, compareContent: true).first)
          print("Mounted step", "Linux write")
          try requestPeer(path)
          await #expect(throws: Failure.self) { try await edits.publish(proposed) }
          try #require(try Data(contentsOf: item) == local)
          print("Mounted step", "compare")
          let plan = try await edits.compareServer()
          let conflict = try #require(plan.first { $0.path == path })
          try #require(conflict.difference == .conflict)
          print("Mounted step", "keep both")
          try await edits.resolve(conflict, as: .both)
          let names = try fm.contentsOfDirectory(atPath: point.path).filter {
            $0.hasPrefix("Local-")
          }
          try #require(names.count == 1)
          try Data(names[0].utf8).write(to: retained, options: .withoutOverwriting)
        }
        let name = try String(contentsOf: retained, encoding: .utf8)
        try #require(name.hasPrefix("Local-") && validComponent(name))
        try #require(try Data(contentsOf: item) == other)
        try #require(try Data(contentsOf: point.appendingPathComponent(name)) == local)
        try #require(try Data(contentsOf: source) == large)
        try #require(try Data(contentsOf: submitted) == large)
        try AttributeFixture.verify(submitted)
        let copies = try await edits.recoveryCopies()
        let sent = try #require(copies.first { $0.path == "sent.bin" && $0.local })
        try AttributeFixture.verify(sent.url)
        let export = base.appendingPathComponent(reopen ? "reopened.bin" : "recovered.bin")
        try await edits.exportCopy(sent, to: export)
        try #require(try Data(contentsOf: export) == large)
        try AttributeFixture.verify(export)
        try #require(try MacMetadata.signature(export) == MacMetadata.signature(sent.url))
        if !reopen, let prior = MacMetadata.DiskStamp.read(submitted),
          let saved = MacMetadata.DiskStamp.read(sent.url), prior != saved
        {
          let during = try #require(await edits.attachmentTime)
          try #require(saved.renewed(from: prior, during: during))
          print("PASS system date verified on recovery copy")
        }
      }
      if reopen {
        try await edits.checkExpansionSeal()
        try #require(await client.statistics().requests == 0)
        if interrupted { print("PASS interrupted ejection, review and verified close") }
      }
      print("PASS mounted workflow", profile.kind.rawValue, reopen ? "offline" : "online")
    }
  }
#endif
