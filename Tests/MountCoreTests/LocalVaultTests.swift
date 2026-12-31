import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func vaultRejectsUnsafeNamesAndIncompleteReceipts() throws {
  for name in [
    "", ".", "..", "a/b", "a\\b", "a\nb", ".DS_Store", "mountly.SHA256",
    String(repeating: "a", count: 144),
  ] {
    #expect(throws: Failure.self) { try VaultReceipt.check(name) }
  }
  let digest = Data(SHA256.hash(data: Data()))
  let long = String(repeating: "é", count: 71) + "z"
  let receipt = try VaultReceipt(name: long, digest: digest)
  #expect(try VaultReceipt(reading: receipt.bytes).name == long)
  #expect(try VaultReceipt(reading: receipt.bytes).bytes == receipt.bytes)
  for invalid in [
    Data(), receipt.bytes.dropLast(), receipt.bytes + Data("\n".utf8),
    Data(("G" + String(repeating: "0", count: 63) + "  a\n").utf8),
  ] {
    #expect(throws: Failure.self) { _ = try VaultReceipt(reading: invalid) }
  }
  for pw in [
    "", "short", " space at start", "space at end ",
    "a long\nline here", String(repeating: "é", count: 91),
  ] {
    #expect(throws: Failure.self) { try LocalVault.validate(password: pw) }
  }
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VAULT_FIXTURE"] != nil))
  func localVaultFixture() async throws {
    let env = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(env["MOUNTLY_VAULT_FIXTURE"]), isDirectory: true)
    let binary = URL(fileURLWithPath: try #require(env["MOUNTLY_RCLONE"]))
    let password = try String(contentsOf: folder.appendingPathComponent("secret"), encoding: .utf8)
    let config = folder.appendingPathComponent("configs", isDirectory: true)
    let parent = try await LocalCopyFolder.inspect(folder)
    let url = folder.appendingPathComponent("Relatório 1.bin")
    let source = try await LocalVault.select(url)
    let target = folder.appendingPathComponent("sealed", isDirectory: true)
    do {
      let vault = try LocalVault(password: password, binary: binary, base: config)
      try vault.seal(source, to: target, in: parent) { phase in print("Vault phase", phase) }
    }
    try #require(try FileManager.default.contentsOfDirectory(atPath: target.path).count == 2)
    try #require(try FileManager.default.contentsOfDirectory(atPath: config.path).isEmpty)
    print("PASS sealed and checked", source.bytes)
    let encrypted = try await LocalCopyFolder.inspect(target)
    let reference = try fileDigest(url)
    let recovered = folder.appendingPathComponent("local.bin")
    do {
      let reader = try LocalVault(password: password, binary: binary, base: config)
      guard case .file(let archive) = try reader.inspectContents(target, in: encrypted) else {
        throw LocalVault.invalid
      }
      try #require(archive.name == source.name)
      let check = try await LocalVault.Contents.file(archive).verify()
      try #require(check == LocalVault.Check(files: 1, folders: 0))
      try #require(!FileManager.default.fileExists(atPath: recovered.path))
      let entry = LocalVault.Contents.file(archive)
      let id = try #require(try await entry.verify(identify: true).reference)
      let altered = try VaultReference("MV1-" + String(repeating: "0", count: 64))
      await #expect(throws: Failure.self) {
        try await entry.restore(to: recovered, in: parent, expecting: altered) { _, _, _ in }
      }
      try #require(!FileManager.default.fileExists(atPath: recovered.path))
      try Data(id.text.utf8).write(
        to: folder.appending(path: "reference"), options: .withoutOverwriting)
      print("PASS single vault checked without extracting")
      try await archive.restore(to: recovered, in: parent) { phase in print("Restore phase", phase)
      }
      try #require(try fileDigest(recovered) == reference)
      await #expect(throws: Failure.self) {
        try await archive.restore(to: recovered, in: parent) { _ in }
      }
      try #require(try fileDigest(recovered) == reference)
      #expect(throws: Failure.self) {
        try reader.seal(source, to: target, in: parent) { _ in }
      }
      let race = folder.appendingPathComponent("race")
      #expect(throws: Failure.self) {
        try reader.seal(source, to: race, in: parent) { phase in
          if case .publishing = phase {
            try? Data("second writer".utf8).write(to: race, options: .withoutOverwriting)
          }
        }
      }
      try #require(try Data(contentsOf: race) == Data("second writer".utf8))
      let competing = folder.appendingPathComponent("other.bin")
      await #expect(throws: Failure.self) {
        try await archive.restore(to: competing, in: parent) { phase in
          if case .publishing = phase {
            try? Data("reserved".utf8).write(to: competing, options: .withoutOverwriting)
          }
        }
      }
      try #require(try Data(contentsOf: competing) == Data("reserved".utf8))
      print("PASS restored exact bytes and preserved both competing destinations")
    }
    let flagged = folder.appendingPathComponent("Flagged.txt")
    try Data("Synthetic".utf8).write(to: flagged, options: .withoutOverwriting)
    let mark = Data("0081;6553f100;MountlyLab;;".utf8)
    try #require(
      mark.withUnsafeBytes {
        setxattr(
          flagged.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0,
          XATTR_NOFOLLOW | XATTR_CREATE)
      } == 0)
    let flaggedSource = try await LocalVault.select(flagged)
    let flaggedVault = folder.appendingPathComponent("flagged-vault", isDirectory: true)
    let markedCopy = folder.appendingPathComponent("Recovered.txt")
    do {
      let writer = try LocalVault(password: password, binary: binary, base: config)
      try writer.seal(flaggedSource, to: flaggedVault, in: parent) { _ in }
      let root = try await LocalCopyFolder.inspect(flaggedVault)
      let opened = try writer.inspect(flaggedVault, in: root)
      try await opened.restore(to: markedCopy, in: parent) { _ in }
      for f in [flagged, markedCopy] {
        var attr = Data(count: mark.count)
        let size = attr.withUnsafeMutableBytes {
          getxattr(f.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        try #require(size == mark.count && attr == mark)
      }
      print("PASS inherited original macOS quarantine on new output")
    }

    do {
      let reader = try LocalVault(password: password, binary: binary, base: config)
      try await vaultNames(reader, at: folder, in: parent)
      try await vaultInterruptions(reader, from: source, at: folder, in: parent)
      try await vaultRefusals(reader, at: folder, in: parent)
      let alternate = try LocalVault(password: UUID().uuidString, binary: binary, base: config)
      #expect(throws: Failure.self) { _ = try alternate.inspect(target, in: encrypted) }
    }
    try #require(try FileManager.default.contentsOfDirectory(atPath: config.path).isEmpty)
    try #require(
      try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy {
        !$0.hasPrefix(".Mountly-")
      })
  }
#endif

@Test func vaultValidatesOnlyLocalRedactedProfile() {
  let lines = ["[vault]", "type = crypt", "remote = .", "password = XXX"]
  func valid(_ fields: [String]) -> Bool {
    LocalVault.isLocalConfiguration(Data((fields.joined(separator: "\n") + "\n").utf8))
  }
  #expect(valid(["# redacted"] + lines))
  #expect(!valid(Array(lines.dropLast())))
  #expect(!valid(lines + [lines[2]]))
  #expect(!valid(lines + ["[another]"]))
  #expect(!valid([lines[0], lines[1], "remote = other:", lines[3]]))
}

#if DEBUG
  private func vaultNames(_ reader: LocalVault, at root: URL, in parent: LocalCopyFolder)
    async throws
  {
    let fm = FileManager.default
    let long = String(repeating: "e\u{301}", count: 71) + "x"
    let original = root.appendingPathComponent(long)
    try Data().write(to: original, options: .withoutOverwriting)
    let source = try await LocalVault.select(original)
    try #require(source.name.utf8.count == 143 && source.bytes == 0)
    let target = root.appendingPathComponent("empty-vault", isDirectory: true)
    try reader.seal(source, to: target, in: parent) { _ in }
    try Data("Finder".utf8).write(
      to: target.appendingPathComponent(".DS_Store"), options: .withoutOverwriting)
    let pinned = try await LocalCopyFolder.inspect(target)
    let archive = try reader.inspect(target, in: pinned)
    try #require(archive.name.utf8.elementsEqual(source.name.utf8))
    let restored = root.appendingPathComponent("empty-restore")
    try await archive.restore(to: restored, in: parent) { _ in }
    try #require(try Data(contentsOf: restored).isEmpty)
    let inside = target.appendingPathComponent("forbidden")
    await #expect(throws: Failure.self) {
      try await archive.restore(to: inside, in: pinned) { _ in }
    }
    try #require(!fm.fileExists(atPath: inside.path))
    print("PASS empty content, decomposed Unicode, 143-byte name and Finder metadata")
  }

  private func vaultInterruptions(
    _ reader: LocalVault, from source: LocalVault.Source, at root: URL, in parent: LocalCopyFolder
  ) async throws {
    let fm = FileManager.default
    let sealed = root.appendingPathComponent("sealed", isDirectory: true)
    let directory = try await LocalCopyFolder.inspect(sealed)
    let archive = try reader.inspect(sealed, in: directory)
    let restored = root.appendingPathComponent("cancelled-restore")
    let cancel = Task {
      try await Helper.$wroteBlock.withValue({ count in
        if count > 0 { withUnsafeCurrentTask { $0?.cancel() } }
      }) {
        try await archive.restore(to: restored, in: parent) { _ in }
      }
    }
    await #expect(throws: CancellationError.self) { try await cancel.value }
    try #require(!fm.fileExists(atPath: restored.path))
    let target = root.appendingPathComponent("cancelled-vault", isDirectory: true)
    let stop = Task {
      try reader.seal(source, to: target, in: parent) { phase in
        if case .publishing = phase { withUnsafeCurrentTask { $0?.cancel() } }
      }
    }
    await #expect(throws: CancellationError.self) { try await stop.value }
    try #require(!fm.fileExists(atPath: target.path))
    let interrupted = Task {
      try reader.seal(source, to: target, in: parent) { phase in
        if case .checking = phase { withUnsafeCurrentTask { $0?.cancel() } }
      }
    }
    do {
      try await interrupted.value
      Issue.record("Cancelled verification published a vault")
    } catch let remaining as LocalVault.Incomplete {
      try #require(remaining.folder.deletingLastPathComponent().path == root.path)
      try #require(remaining.folder.lastPathComponent.hasSuffix(".vault.noindex"))
      try #require(try fm.contentsOfDirectory(atPath: remaining.folder.path).count == 2)
      try fm.removeItem(at: remaining.folder)
    }
    try #require(!fm.fileExists(atPath: target.path))
    let changed = root.appendingPathComponent("changing")
    try Data("before".utf8).write(to: changed, options: .withoutOverwriting)
    let selected = try await LocalVault.select(changed)
    #expect(throws: Failure.self) {
      try reader.seal(selected, to: target, in: parent) { phase in
        if case .publishing = phase {
          try? Data("new version".utf8).write(to: changed, options: .atomic)
        }
      }
    }
    try #require(try Data(contentsOf: changed) == Data("new version".utf8))
    try #require(!fm.fileExists(atPath: target.path))
    print(
      "PASS cancelled plaintext stream, cancelled checks, reviewed leftovers and source replacement"
    )
  }
#endif

#if DEBUG
  private func vaultRefusals(
    _ reader: LocalVault, at root: URL, in parent: LocalCopyFolder
  ) async throws {
    let fm = FileManager.default
    let original = root.appendingPathComponent("sealed", isDirectory: true)
    let copy = root.appendingPathComponent("damaged", isDirectory: true)
    let moved = root.appendingPathComponent("moved", isDirectory: true)
    let destination = root.appendingPathComponent("must-not-exist")
    try fm.copyItem(at: original, to: copy)
    let snapshot = try await LocalCopyFolder.inspect(copy)
    let archive = try reader.inspect(copy, in: snapshot)
    #expect(throws: Failure.self) { _ = try reader.inspect(original, in: snapshot) }
    let mainObject = try #require(
      archive.inventory.first(where: { $0.value.modified.bytes > 1024 }))
    let dataFile = copy.appendingPathComponent(mainObject.key)
    let hard = root.appendingPathComponent("second-link")
    try fm.linkItem(at: dataFile, to: hard)
    #expect(throws: Failure.self) { _ = try reader.inspect(copy, in: snapshot) }
    try fm.removeItem(at: hard)
    let link = root.appendingPathComponent("external")
    try fm.moveItem(at: dataFile, to: link)
    #expect(throws: Failure.self) { _ = try reader.inspect(copy, in: snapshot) }
    try fm.createSymbolicLink(at: dataFile, withDestinationURL: link)
    #expect(throws: Failure.self) { _ = try reader.inspect(copy, in: snapshot) }
    try fm.removeItem(at: dataFile)
    try fm.moveItem(at: link, to: dataFile)
    let confirmed = try reader.inspect(copy, in: snapshot)
    await #expect(throws: Failure.self) {
      try await confirmed.restore(to: destination, in: parent) { phase in
        if case .publishing = phase {
          try? FileManager.default.moveItem(at: copy, to: moved)
          try? FileManager.default.copyItem(at: original, to: copy)
        }
      }
    }
    try #require(fm.fileExists(atPath: moved.path))
    try #require(!fm.fileExists(atPath: destination.path))
    let altered = try await LocalCopyFolder.inspect(copy)
    let file = try FileHandle(forWritingTo: dataFile)
    try file.truncate(atOffset: 129)
    try file.close()
    let truncated = try reader.inspect(copy, in: altered)
    await #expect(throws: Failure.self) { try await LocalVault.Contents.file(truncated).verify() }
    await #expect(throws: Failure.self) {
      try await truncated.restore(to: destination, in: parent) { _ in }
    }
    try #require(!fm.fileExists(atPath: destination.path))
    let flagged = root.appendingPathComponent("flagged-vault", isDirectory: true)
    let marked = try await LocalCopyFolder.inspect(flagged)
    let mark = Data("0081;6553f101;MountlyLab;;".utf8)
    try #require(
      mark.withUnsafeBytes {
        setxattr(
          flagged.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0,
          XATTR_NOFOLLOW | XATTR_CREATE)
      } == 0)
    #expect(throws: Failure.self) { _ = try reader.inspect(flagged, in: marked) }
    print(
      "PASS hard links, symbolic links, missing object, folder swap, truncation and conflicting provenance refused"
    )
  }
#endif

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_INDICATOR_BUNDLE"] != nil))
func packagedRcloneMatchesBuildOption() throws {
  let env = ProcessInfo.processInfo.environment
  let url = URL(filePath: try #require(env["MOUNTLY_INDICATOR_BUNDLE"]))
  let bundle = try #require(Bundle(url: url))
  let client = Helper.bundledRclone(in: bundle)
  if env["MOUNTLY_RCLONE_ARCHIVE", default: ""].isEmpty {
    #expect(client == nil)
    return
  }
  let executable = try #require(client)
  #expect(executable.path == url.appending(path: "Contents/Helpers/rclone").path)
  let version = try Helper.run(executable, ["version"], limit: 4096, timeout: 5)
  let first = try #require(String(decoding: version, as: UTF8.self).split(separator: "\n").first)
  let license = try String(
    contentsOf: url.appending(path: "Contents/Resources/Licenses/rclone.txt"), encoding: .utf8)
  #expect(first.hasPrefix("rclone v") && license.hasPrefix(first + "\n"))
  #expect(license.contains("Permission is hereby granted"))
}

@Test func vaultRejectsSizeOverflowBeforeSpendingAnySpace() throws {
  for bytes: Int64 in [.min, -1, .max] {
    #expect(throws: Failure.self) { _ = try LocalVault.estimatedStorage(for: bytes) }
  }
  #expect(try LocalVault.estimatedStorage(for: 0) > 0)
  let gigabyte: Int64 = 1 << 30
  #expect(try LocalVault.estimatedStorage(for: gigabyte) > gigabyte)
}
