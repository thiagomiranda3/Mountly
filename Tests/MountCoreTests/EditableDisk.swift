import Foundation
import Testing

@testable import MountCore

func verifyEditing(_ account: Account) async throws {
  var settings = account
  settings.profile.root = settings.profile.root.appendingRemote(
    "Workspace-" + settings.profile.kind.rawValue)
  let remote = try Storage(settings)
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let disks = root.appendingPathComponent("disks")
  let logs = root.appendingPathComponent("pending")
  let temp = root.appendingPathComponent("other")
  for pass in 0...1 {
    let client = try Storage(settings)
    let bridge = try await Bridge.editing(client, base: disks, journals: logs)
    let session = try #require(bridge.edits)
    let point = try await Mount.attach(bridge)
    do {
      let values = try point.resourceValues(forKeys: [
        .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsEjectableKey,
      ])
      #expect(
        values.volumeIsLocal == true && values.volumeIsReadOnly == false
          && values.volumeIsEjectable == true)
      let largeURL = point.appendingPathComponent("partial.bin")
      let marker = Data("Mountly".utf8)
      let offset = (2 << 20) - 3
      let original = point.appendingPathComponent("original.txt")
      let nested = point.appendingPathComponent("Nested/ação.txt")
      let conflict = point.appendingPathComponent("changed.txt")
      let retained = point.appendingPathComponent("later.txt")
      let local = Data("local version".utf8)
      let external = Data("external changes".utf8)
      if pass == 0 {
        await #expect(throws: Failure.self) {
          try await Bridge.editing(client, base: disks, journals: logs)
        }
        let initial = try await session.review()
        print("Disk changes initial", initial.map(\.path))
        #expect(initial.isEmpty)
        try fm.createDirectory(
          at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Hello".utf8).write(to: nested, options: .atomic)
        let f = try FileHandle(forUpdating: original)
        try f.seek(toOffset: 2)
        try f.write(contentsOf: Data("XY".utf8))
        try f.synchronize()
        try f.close()
        let changes = try await session.review()
        print("Disk changes edited", changes.map(\.path))
        #expect(Set(changes.map(\.path)) == Set(["original.txt", "Nested/ação.txt"]))
        for change in changes { try await session.publish(change) }
        let partial = try FileHandle(forUpdating: largeURL)
        try partial.seek(toOffset: UInt64(offset))
        try partial.write(contentsOf: marker)
        try partial.synchronize()
        try partial.close()
        let patch = try #require(try await session.review(only: "partial.bin").first)
        try await session.publish(patch)
        remote.refresh()
        let version = try await remote.stat("partial.bin")
        let check = try await remote.read(
          "partial.bin", entry: version, at: Int64(offset), count: marker.count)
        #expect(check == marker)
        // Simulate an independent replacement. On the next mount the shadow
        // still needs the *old* sectors surrounding our seven-byte patch.
        try external.write(to: temp)
        try await remote.apply(.put(temp, version), to: "partial.bin")
        let synced = try await session.review()
        #expect(synced.isEmpty)
        try local.write(to: conflict, options: .atomic)
        let changed = try #require(try await session.review().first { $0.path == "changed.txt" })
        try external.write(to: temp)
        let old = try await remote.stat("changed.txt")
        try await remote.apply(.put(temp, old), to: "changed.txt")
        await #expect(throws: Failure.self) { try await session.publish(changed) }
        let journals = try fm.contentsOfDirectory(
          at: logs.appendingPathComponent(settings.profile.id.uuidString),
          includingPropertiesForKeys: nil)
        let pending = try PendingUpload(folder: #require(journals.first))
        #expect(pending.state == "conflict")
        #expect(try Data(contentsOf: pending.file) == local)
        try Data("pending".utf8).write(to: retained)
        if settings.profile.kind == .sftp {
          let cut = point.appendingPathComponent("cut.txt")
          let payload = Data("fixture-interrupt-upload".utf8) + Data(repeating: 88, count: 1 << 20)
          try payload.write(to: cut)
          let next = try #require(try await session.review(only: "cut.txt").first)
          await #expect(throws: Failure.self) { try await session.publish(next) }
          let staged = try fm.contentsOfDirectory(
            at: logs.appendingPathComponent(settings.profile.id.uuidString),
            includingPropertiesForKeys: nil
          ).map { try PendingUpload(folder: $0) }
          let interrupted = try #require(staged.first { $0.path == "cut.txt" })
          #expect(interrupted.state == "unconfirmed")
          let saved = try Data(contentsOf: interrupted.file)
          let intact = saved == payload
          #expect(intact)
          try fm.removeItem(at: cut)
        }
      } else {
        let localLarge = try Data(contentsOf: largeURL)
        let preserved =
          localLarge.count == 4 << 20
          && localLarge.withUnsafeBytes { buf in
            let b = buf.bindMemory(to: UInt8.self)
            for i in b.indices {
              let expected =
                (offset..<(offset + marker.count)).contains(i)
                ? marker[i - offset] : UInt8(truncatingIfNeeded: i)
              if b[i] != expected { return false }
            }
            return true
          }
        #expect(preserved)
        #expect(try Data(contentsOf: retained) == Data("pending".utf8))
        #expect(try Data(contentsOf: conflict) == local)
        #expect(try Data(contentsOf: nested) == Data("Hello".utf8))
        let plan = try await session.review()
        #expect(Set(plan.map(\.path)) == Set(["changed.txt", "later.txt"]))
        try await session.publish(#require(plan.first { $0.path == "later.txt" }))
        let stale = try #require(try await session.review(only: "later.txt").first)
        try Data("changed after review".utf8).write(to: retained, options: .atomic)
        await #expect(throws: Failure.self) { try await session.publish(stale) }
        try fm.removeItem(at: retained)
        remote.refresh()
        #expect(try await remote.stat("later.txt").size == 7)
      }
      #expect(try Data(contentsOf: original) == Data("abXYefgh".utf8))
      remote.refresh()
      for (path, text) in [
        ("original.txt", "abXYefgh"), ("Nested/ação.txt", "Hello"),
        ("changed.txt", "external changes"),
      ] {
        let e = try await remote.stat(path)
        let data = try await remote.read(path, entry: e, at: 0, count: Int(e.size))
        #expect(data == Data(text.utf8))
      }
      print("Editing test", settings.profile.kind, pass)
    } catch { Issue.record(error) }
    try await Mount.ejectImage(point)
    bridge.stop()
    rmdir(point.path)
  }
  try fm.removeItem(at: root)
}
