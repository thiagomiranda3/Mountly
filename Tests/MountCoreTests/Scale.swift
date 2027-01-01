import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_SCALE_PORT"] != nil))
func scaleSFTP() async throws {
  let env = ProcessInfo.processInfo.environment
  var p = Profile()
  p.name = "Bench-" + String(p.id.uuidString.prefix(6))
  p.user = "fixture"
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_SCALE_PORT"].flatMap(Int.init))
  p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
  p.key = try #require(env["MOUNTLY_TEST_KEY"])
  let client = try Storage(Account(p))
  let big = try await client.stat("large")
  #expect(big.size == 100 << 30)
  let ranged = try await client.read("large", entry: big, at: 50 << 30, count: 1 << 20)
  #expect(ranged.first == 88 && ranged.count == 1 << 20)
  let stream = try await client.stat("stream")
  if env["MOUNTLY_FAST_TEST"] == nil {
    for size in [256 << 10, 1 << 20, 4 << 20] {
      var pos: Int64 = 0
      let start = Date()
      while pos < stream.size {
        let bytes = try await client.read("stream", entry: stream, at: pos, count: size)
        guard bytes.count == size else { throw Failure("Short read") }
        pos += Int64(bytes.count)
      }
      print("Mountly SFTP 128MiB", size, Date().timeIntervalSince(start), "seconds")
    }
    let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: copy) }
    let before = try await client.metrics().0
    let copyStart = Date()
    try await client.download("stream", to: copy, control: DownloadControl()) { _, _ in }
    let seconds = Date().timeIntervalSince(copyStart)
    let requests = try await client.metrics().0 - before
    print("download 128MiB", seconds, "seconds", requests, "requests")
    #expect(try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize == 128 << 20)
  }
  if env["MOUNTLY_LOCAL_TEST"] == "1" {
    var mounted = p
    mounted.root = "streaming"
    let storage = try Storage(Account(mounted))
    let start = Date()
    let bridge = try await Bridge.local(storage)
    let url = try await Mount.attach(bridge)
    do {
      let values = try url.resourceValues(forKeys: [
        .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsBrowsableKey,
      ])
      #expect(
        values.volumeIsLocal == true && values.volumeIsEjectable == true
          && values.volumeIsBrowsable == true)
      let initial = await storage.statistics()
      print(
        "Mounted local SFTP", Date().timeIntervalSince(start), "seconds, upstream", initial.bytes)
      #expect(initial.bytes == 0)
      let file = try FileHandle(forReadingFrom: url.appendingPathComponent("large"))
      try file.seek(toOffset: 50 << 30)
      let then = Date()
      let bytes = try file.read(upToCount: 4096)
      try file.close()
      let elapsed = Date().timeIntervalSince(then)
      #expect(bytes?.first == 88 && bytes?.count == 4096)
      try await Task.sleep(for: .seconds(1))
      let final = await storage.statistics()
      print(
        "Local disk 4KiB at 50GiB", elapsed, "seconds, upstream", final.bytes, "requests",
        final.requests - initial.requests)
      #expect(final.bytes >= 4096 && final.bytes < 16 << 20)
      if env["MOUNTLY_LOCAL_STREAM"] == "1" {
        let started = Date()
        let sequential = try FileHandle(forReadingFrom: url.appendingPathComponent("stream"))
        defer { try? sequential.close() }
        var offset = 0
        while let part = try sequential.read(upToCount: 1 << 20), !part.isEmpty {
          if offset == 0 { #expect(part.first == 65) }
          if offset + part.count == 128 << 20 { #expect(part.last == 67) }
          offset += part.count
        }
        let after = await storage.statistics()
        #expect(offset == 128 << 20)
        print(
          "Local disk sequential 128MiB", Date().timeIntervalSince(started), "seconds, requests",
          after.requests - final.requests)
      }
    } catch { Issue.record(error) }
    try await Mount.ejectImage(url, owner: bridge)
    bridge.stop()
    rmdir(url.path)
    if env["MOUNTLY_MANY_MOUNT"] == "1" {
      mounted.root = "many"
      let begin = Date()
      let disk = try await Bridge.local(Storage(Account(mounted)))
      let point = try await Mount.attach(disk)
      do {
        let attached = Date()
        let root = try FileManager.default.contentsOfDirectory(atPath: point.path)
        try #require(root.count == 1)
        let folder = point.appendingPathComponent(root[0])
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        print(
          "Local disk 100k", names.count, "mounted in", attached.timeIntervalSince(begin),
          "enumerated in", Date().timeIntervalSince(attached))
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
          print("Scale test peak RSS including enumeration", usage.ru_maxrss, "bytes")
        }
        #expect(names.count == 100000)
        disk.storage.resetSession()
        let before = await disk.storage.statistics()
        let started = ContinuousClock.now
        let finalPage = try await disk.searchIndex(".TXT", skip: 99960)
        let elapsed = ContinuousClock.now - started
        let after = await disk.storage.statistics()
        #expect(finalPage.total == 100000 && finalPage.entries.count == 40 && !finalPage.more)
        #expect(finalPage.rows(in: "unrelated").last?.id == "file-099999.txt")
        #expect(
          !after.connected && before.requests == after.requests && before.bytes == after.bytes)
        print(
          "Offline index search 100k", elapsed, "new requests", after.requests - before.requests)
        for name in ["file-000000.txt", "file-099999.txt"] {
          let visible = try await disk.finderPath(name)
          #expect(visible == root[0] + "/" + name)
          #expect(try await disk.remotePath(visible) == name)
          #expect(
            try Data(contentsOf: point.appendingPathComponent(visible))
              == Data(repeating: 120, count: 42))
        }
      } catch { Issue.record(error) }
      try await Mount.ejectImage(point, owner: disk)
      disk.stop()
      rmdir(point.path)
    }
  }
  if env["MOUNTLY_SCALE_MOUNT"] == "1" {
    var mounted = p
    mounted.root = "streaming"
    let storage = try Storage(Account(mounted))
    let bridge = try Bridge(storage)
    let mount = try await Mount.attach(bridge)
    do {
      let start = Date()
      let file = try FileHandle(forReadingFrom: mount.appendingPathComponent("stream"))
      try file.seek(toOffset: 64 << 20)
      let bytes = try file.read(upToCount: 4096)
      try file.close()
      #expect(bytes?.count == 4096 && bytes?.first == 66)
      let elapsed = Date().timeIntervalSince(start)
      try await Task.sleep(for: .seconds(2))
      print(
        "Finder client 4KiB at 64MiB", elapsed, "seconds, upstream bytes",
        try await storage.transferred())
      if env["MOUNTLY_FAST_TEST"] == nil {
        let before = await storage.statistics()
        let started = Date()
        let sequential = try FileHandle(forReadingFrom: mount.appendingPathComponent("stream"))
        defer { try? sequential.close() }
        var offset = 0
        let marks = [0: UInt8(65), 64 << 20: 66, (128 << 20) - 1: 67]
        while let chunk = try sequential.read(upToCount: 1 << 20), !chunk.isEmpty {
          for (position, mark) in marks where (offset..<(offset + chunk.count)).contains(position) {
            try #require(chunk[position - offset] == mark)
          }
          offset += chunk.count
        }
        #expect(offset == 128 << 20)
        let after = await storage.statistics()
        print(
          "Mounted sequential 128MiB", Date().timeIntervalSince(started), "seconds",
          after.requests - before.requests, "requests", after.bytes - before.bytes, "upstream bytes"
        )
      }
    } catch { Issue.record(error) }
    try await Mount.detach(mount)
    bridge.stop()
    rmdir(mount.path)
    if env["MOUNTLY_MANY_MOUNT"] == "1" {
      mounted.root = "many"
      mounted.readOnly = false
      let directoryBridge = try Bridge(Storage(Account(mounted)))
      let directoryMount = try await Mount.attach(directoryBridge)
      do {
        let start = Date()
        let names = try FileManager.default.contentsOfDirectory(atPath: directoryMount.path)
        print("Mounted 100k directory", names.count, Date().timeIntervalSince(start), "seconds")
        try #require(names.count == 50)
        let searchStart = Date()
        let result = try await directoryBridge.storage.search("", query: "FILE-099999")
        #expect(result.entries.map(\.name) == ["file-099999.txt"])
        let visible = try await directoryBridge.finderPath("file-099999.txt")
        #expect(visible == names.sorted().last! + "/file-099999.txt")
        print("100k search and resolve", Date().timeIntervalSince(searchStart), "seconds")
        let page = try await directoryBridge.storage.search("", query: "")
        #expect(page.entries.count == 60 && page.more)
        let end = try await directoryBridge.storage.search("", query: "", skip: 99970)
        #expect(end.entries.count == 30 && !end.more)
        for name in [names.sorted().first!, names.sorted().last!] {
          let children = try FileManager.default.contentsOfDirectory(
            atPath: directoryMount.appendingPathComponent(name).path)
          #expect(children.count == 2000)
          let sample = try #require(children.first)
          let resolved = try await directoryBridge.remotePath(name + "/" + sample)
          #expect(resolved == sample)
          let fileURL = directoryMount.appendingPathComponent(name).appendingPathComponent(
            children.sorted()[name == names.sorted().first! ? 0 : 1999])
          #expect(try Data(contentsOf: fileURL) == Data(repeating: 120, count: 42))
          #expect(throws: (any Error).self) { try Data("changed".utf8).write(to: fileURL) }
        }
      } catch { Issue.record(error) }
      try await Mount.detach(directoryMount)
      directoryBridge.stop()
      rmdir(directoryMount.path)
    }
  }
  if env["MOUNTLY_FAST_TEST"] != nil { return }
  let start = Date()
  let many = try await client.list("many")
  #expect(many.count == 100000)
  print("Mountly SFTP 100k", Date().timeIntervalSince(start), "seconds")
  let prior = try await client.metrics().0
  let initial = try await client.snapshot("many").1
  for _ in 0..<100 {
    let next = try await client.snapshot("many").1
    #expect(next == initial)
  }
  let cached = Date()
  for _ in 0..<100 { _ = try await client.list("many") }
  #expect(try await client.metrics().0 == prior)
  print("100 cached listings", Date().timeIntervalSince(cached), "seconds")
}

@Test func s3PrefixUsesExactBytes() throws {
  let key = "cafe\u{301}/file"
  let xml = Data(
    "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>\(key)</Key><Size>1</Size></Contents></ListBucketResult>"
      .utf8)
  #expect(throws: Failure.self) { try Listing.s3(xml, prefix: "café/") }
  #expect(try Listing.s3(xml, prefix: "cafe\u{301}/").0.first?.name == "file")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INTERRUPTED_PORT"] != nil))
func boundedCatalog() async throws {
  let env = ProcessInfo.processInfo.environment
  var p = Profile()
  p.kind = .s3
  p.bucket = "mountly-million"
  p.name = "Scale"
  p.host = "127.0.0.1"
  p.port = try #require(env["MOUNTLY_INTERRUPTED_PORT"].flatMap(Int.init))
  p.user = "fixture"
  p.allowPlain = true
  let client = try Storage(Account(p, secret: "test-only"))
  for remaining in [0, 25, 1000, 1001] {
    let before = await client.statistics()
    do {
      _ = try await client.imageEntries("", remaining: remaining)
      Issue.record("Accepted a partial index")
    } catch let failure as Failure {
      #expect(failure.status == 409 && failure.message.contains("200"))
    }
    let after = await client.statistics()
    #expect(after.requests - before.requests == remaining / 1000 + 1)
    #expect(after.entries == 0 && after.bytes == 0)
  }
  if env["MOUNTLY_INDEX_TEST"] == "1" {
    let before = await client.statistics()
    let start = ContinuousClock.now
    do {
      _ = try await Bridge.local(client)
      Issue.record("Accepted a truncated disk")
    } catch let failure as Failure {
      #expect(failure.status == 409 && failure.message.contains("150"))
    }
    let after = await client.statistics()
    #expect(after.requests - before.requests == 151)
    #expect(after.entries == 0 && after.bytes == 0)
    print(
      "PASS million-object catalog, 151 requests, 0 partial entries", ContinuousClock.now - start)
  }
  let visible = try await client.browse("")
  #expect(await client.statistics().entries == 0)
  #expect(visible.items.count == 60 && visible.next == "60")
}
