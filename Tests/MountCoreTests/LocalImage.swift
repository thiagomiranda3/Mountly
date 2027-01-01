import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LOCAL_TEST"] == "1"))
func localDisk() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Disco " + String(p.id.uuidString.prefix(5))
  let storage = try Storage(Account(p))
  let bridge = try await Bridge.local(storage)
  let start = Date()
  let point = try await Mount.attach(bridge)
  do {
    let values = try point.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsReadOnlyKey, .volumeNameKey,
      .volumeTotalCapacityKey,
    ])
    print("Local disk", point.path, values.allValues, Date().timeIntervalSince(start))
    #expect(values.volumeIsLocal == true)
    #expect(values.volumeIsEjectable == true)
    #expect(values.volumeIsReadOnly == true)
    #expect((values.volumeTotalCapacity ?? 0) >= 100 << 30)
    #expect(try Data(contentsOf: point.appendingPathComponent("Leia-me.txt")) == Demo.hello)
    #expect(try Data(contentsOf: point.appendingPathComponent("Exemplos/Montanha.pdf")) == Demo.pdf)
    if ProcessInfo.processInfo.environment["MOUNTLY_QUICKLOOK_TEST"] == "1" {
      let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: output) }
      try await Mount.launch(
        "/usr/bin/qlmanage",
        [
          "-t", "-s", "320", "-o", output.path,
          point.appendingPathComponent("Exemplos/Montanha.pdf").path,
        ])
      let thumbnails = try FileManager.default.contentsOfDirectory(atPath: output.path)
      #expect(thumbnails.contains(where: { $0.hasSuffix(".png") }))
    }
    let big = try FileHandle(forReadingFrom: point.appendingPathComponent("Exemplos/100 GiB.bin"))
    try big.seek(toOffset: 50 << 30)
    #expect(try big.read(upToCount: 4096) == Data(count: 4096))
    try big.close()
    #expect(throws: (any Error).self) {
      try Data("No".utf8).write(to: point.appendingPathComponent("No.txt"))
    }
  } catch { Issue.record(error) }
  try await Mount.ejectImage(point, owner: bridge)
  bridge.stop()
  rmdir(point.path)
}

func verifyDisk(_ account: Account) async throws {
  let storage = try Storage(account)
  let bridge = try await Bridge.local(storage)
  let point = try await Mount.attach(bridge)
  do {
    let details = try point.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsEjectableKey, .volumeIsBrowsableKey,
    ])
    #expect(
      details.volumeIsLocal == true && details.volumeIsReadOnly == true
        && details.volumeIsBrowsable == true && details.volumeIsEjectable == true)
    #expect(
      try Data(contentsOf: point.appendingPathComponent("Ação 1.txt"))
        == Data("0123456789abcdef".utf8))
    let large = try Data(contentsOf: point.appendingPathComponent("stream.bin"))
    let matches = large.withUnsafeBytes { buf in
      let u8 = buf.bindMemory(to: UInt8.self)
      return u8.count == 4 << 20 && !u8.indices.contains { u8[$0] != UInt8(truncatingIfNeeded: $0) }
    }
    #expect(matches)
    if account.profile.kind != .s3 {
      let folder = point.appendingPathComponent("files")
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1000)
      #expect(try Data(contentsOf: folder.appendingPathComponent("999")).isEmpty)
    }
    print("Verified local disk", account.profile.kind, large.count)
  } catch { Issue.record(error) }
  try await Mount.ejectImage(point, owner: bridge)
  bridge.stop()
  rmdir(point.path)
}

@Test func diskNames() throws {
  for names in [
    ["Example", "example"], ["Ação", "AÇÃO"], ["bad:name"], ["test."], ["bad?"], ["bad|name"],
  ] {
    #expect(throws: Failure.self) { try ExFAT.validate(names.map { Entry(name: $0) }) }
  }
  try ExFAT.validate(["👋.txt", "Ação 02.txt", "test (2).txt"].map { Entry(name: $0) })
  let previous = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(Profile()))
  #expect(!previous.usesLocalDisk)
  var p = previous
  p.localDisk = true
  #expect(p.usesLocalDisk)
  p.readOnly = false
  #expect(!p.usesLocalDisk)
}

// Ask the OS to verify the generated filesystem on a new, unmounted,
// read-only demo device. Never select a device by name or by disk number.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VERIFY_IMAGE"] == "1"))
func verifyImage() async throws {
  var p = Profile()
  p.name = "Mountly"
  p.kind = .demo
  let bridge = try await Bridge.local(Storage(Account(p)))
  defer { bridge.stop() }
  let url = try await bridge.start().appendingPathComponent("Mountly.dmg")
  // The OS reads the image from this process. Do not occupy a Swift worker
  // waiting for the diskutil pipe while the server is handling those reads.
  let data: Data = try await withCheckedThrowingContinuation { result in
    DispatchQueue.global(qos: .utility).async {
      result.resume(
        with: Result {
          let proc = Process()
          let pipe = Pipe()
          proc.executableURL = URL(filePath: "/usr/sbin/diskutil")
          proc.arguments = [
            "image", "attach", "--readOnly", "--noMount", "--plist", url.absoluteString,
          ]
          proc.standardOutput = pipe
          proc.standardError = FileHandle.nullDevice
          try proc.run()
          let data = pipe.fileHandleForReading.readDataToEndOfFile()
          proc.waitUntilExit()
          guard proc.terminationStatus == 0 else { throw Failure("diskutil image attach") }
          return data
        })
    }
  }
  let response =
    try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  let entities = response?["system-entities"] as? [[String: Any]]
  let disk = try #require(entities?.first?["dev-entry"] as? String)
  try #require(disk.wholeMatch(of: /disk[0-9]+/) != nil)
  do {
    try await Mount.launch("/usr/sbin/diskutil", ["verifyVolume", disk])
  } catch { Issue.record(error) }
  try await Mount.launch("/usr/sbin/diskutil", ["eject", disk])
}

@Test func offlineIndexSearch() async throws {
  var p = Profile()
  p.name = "Index"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let bridge = try await Bridge.local(storage)
  storage.resetSession()
  let cold = await storage.statistics()
  let matches = try await bridge.searchIndex("exémplos/MONTANHA")
  let hit = try #require(matches.rows(in: "elsewhere").first)
  #expect(hit.id == "Exemplos/Montanha.pdf")
  #expect(try await bridge.finderPath(hit.id) == hit.id)
  #expect(try await bridge.searchIndex(" .BiN ").entries.first?.name == "100 GiB.bin")
  #expect(try await bridge.searchIndex("Montanha", skip: 1).entries.isEmpty)
  #expect(try await bridge.searchIndex("   ").entries.isEmpty)
  let files = try await bridge.searchIndex("", filter: .init(.files))
  #expect(files.total == 3 && files.entries.allSatisfy { !$0.directory })
  let pdf = try await bridge.searchIndex("exemplos/", filter: .init(.files, fileExtension: ".PDF"))
  #expect(pdf.rows(in: "ignored").map(\.id) == ["Exemplos/Montanha.pdf"])
  let folders = try await bridge.searchIndex(" ", filter: .init(.folders))
  #expect(folders.entries.map(\.name) == ["Exemplos"])
  let folderFiles = try await bridge.search("", query: "", filter: .init(.files))
  #expect(folderFiles.entries.map(\.name) == ["Leia-me.txt"])
  let after = await storage.statistics()
  #expect(after.requests == cold.requests && after.bytes == cold.bytes)
  #expect(!after.connected)
}

@Test func favoriteScopeAndMissingFolders() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let folder = root.appendingPathComponent("Projeto/2026", isDirectory: true)
  try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  #expect(try await FavoriteFolders.resolve("Projeto/2026", under: root).path == folder.path)
  try fm.removeItem(at: folder)
  await #expect(throws: Failure.self) {
    try await FavoriteFolders.resolve("Projeto/2026", under: root)
  }
  try fm.createSymbolicLink(at: folder, withDestinationURL: root)
  await #expect(throws: Failure.self) {
    try await FavoriteFolders.resolve("Projeto/2026", under: root)
  }
  await #expect(throws: Failure.self) {
    try await FavoriteFolders.resolve("../outside", under: root)
  }
  var p = Profile()
  let key = p.favoritesKey
  p.name = "Changed"
  #expect(p.favoritesKey == key)
  p.root = "different"
  #expect(p.favoritesKey != key)
}

@Test func compatibilityPaths() throws {
  let deep = Array(repeating: "dir", count: 128)
  try ExFAT.validate([Entry(name: "file")], in: deep.dropLast().joined(separator: "/"))
  #expect(throws: Failure.self) {
    try ExFAT.validate([Entry(name: "file")], in: deep.joined(separator: "/"))
  }
  do {
    try ExFAT.validate([Entry(name: "Foto"), Entry(name: "FOTO")], in: "Eventos")
    Issue.record("Case collision was accepted")
  } catch let error as Failure {
    #expect(error.message.contains("/Eventos/Foto"))
    #expect(error.message.contains("/Eventos/FOTO"))
  }
  do {
    _ = try Listing.checked([Entry(name: "é"), Entry(name: "e\u{301}")], in: "Pasta")
    Issue.record("Unicode collision was accepted")
  } catch let error as Failure {
    #expect(error.message.contains("Unicode"))
    let paths = error.message.split(separator: "\n").filter { $0.hasPrefix("/Pasta/") }
    #expect(Set(paths).count == 2)
  }
  do {
    _ = try Listing.checked([Entry(name: "a\nb")], in: "Pasta")
    Issue.record("Invalid name was accepted")
  } catch let error as Failure {
    #expect(error.message.contains("/Pasta/a\\nb"))
    #expect(!error.message.contains("a\nb"))
  }
}
