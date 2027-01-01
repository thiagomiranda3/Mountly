#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  extension FinderRoundTrip {
    /// WebDAVFS may discard the first connection during extraction and
    /// request the end of the file again. Exercise the suffix before LOCK.
    func resumeExtraction(_ kind: Provider, inFlight: Bool) async throws {
      let p = try profile(kind, hidden: true, writable: true)
      let logs = root.appending(path: "journal")
      let storage = try Storage(Account(p, secret: "test-only"))
      let client = try await NetworkVolume(storage, logs: logs)
      defer { client.stop() }
      let native = ["User-Agent": "WebDAVFS/3.0.0"]
      let folder = inFlight ? "Pending" : "Extract"
      let temp = folder + "/.BC.T_test01"
      let path = folder + "/Amostra.bin"
      var data = Data()
      let part = Data((0..<256).map { UInt8($0) })
      for _ in 0..<16_384 { data.append(part) }
      data.append(33)
      let create = try await client.call("PUT", temp, native, data: Data())
      try #require(create.status == 201)
      let opened = try await client.call("LOCK", temp, native)
      let first = try #require(opened["Lock-Token"])
      var locked = native
      locked["If"] = "(" + first + ")"
      let write = try await client.call("PUT", temp, locked, data: data)
      try #require(write.status == 204)
      let closed = try await client.call("UNLOCK", temp, ["Lock-Token": first])
      try #require(closed.status == 204)
      var move = native
      move["Destination"] = client.root.appending(path: path).absoluteString
      move["Overwrite"] = "F"
      let moved = try await client.call("MOVE", temp, move)
      try #require(moved.status == 201)
      let reading = try await client.call("LOCK", path, native)
      let token = try #require(reading["Lock-Token"])
      let count = 147_456
      func reopen() async throws -> String {
        let opened = try await client.call("LOCK", path, native)
        try #require(opened.status == 200, "\(kind.rawValue) rejected a metadata reopen \(folder)")
        return try #require(opened["Lock-Token"])
      }
      func closeRead() async throws {
        let done = try await client.call("UNLOCK", path, ["Lock-Token": token])
        try #require(done.status == 204)
      }
      let second: String
      if inFlight {
        // WebDAVFS may unlock and immediately reopen to apply chmod
        // over another connection before the first GET is retired.
        var early: String?
        try await client.readPrefixAndClose(path, bytes: data, count: count) {
          try await closeRead()
          early = try await reopen()
        }
        second = try #require(early)
      } else {
        try await client.readPrefixAndClose(path, bytes: data, count: count)
        try await closeRead()
        var headers = native
        headers["Range"] = "bytes=\(count)-"
        let resumed = try await client.call("GET", path, headers)
        try #require(resumed.status == 206 && resumed.data == data.dropFirst(count))
        second = try await reopen()
      }
      // A metadata-only lock rejects a PUT and preserves the local edit.
      locked["If"] = "(" + second + ")"
      let change = Data("unsaved edit".utf8)
      let put = try await client.call("PUT", path, locked, data: change)
      try #require(put.status == 412)
      let unlock = try await client.call("UNLOCK", path, ["Lock-Token": second])
      try #require(unlock.status == 204)
      let cleanup = try await client.call("DELETE", path, native)
      try #require(cleanup.status >= 400)
      let entries = try FileManager.default.contentsOfDirectory(
        at: logs.appending(path: p.id.uuidString), includingPropertiesForKeys: nil)
      try #require(entries.count == 1)
      let pending = try PendingUpload(folder: entries[0])
      let saved = root.appending(path: kind.rawValue + "-" + folder + "-recovered.bin")
      let verified = try pending.export(to: saved, in: await LocalCopyFolder.inspect(root))
      try #require(verified)
      try #require(Data(contentsOf: saved) == change)
      print("PASS archive metadata-only lock and recovered edit", kind.rawValue, folder)
    }
  }
#endif
