import Foundation
import Testing

@testable import MountCore

@Test func vaultReferenceRequiresExactFormatAndKeepsDiagnosticsPrivate() throws {
  let digest = String(repeating: "0123456789abcdef", count: 4)
  let sample = "MV1-" + digest
  #expect(try VaultReference(" " + sample + "\n").text == sample)
  #expect(try String(reflecting: VaultReference(sample)) == "VaultReference")
  for input in [
    "", digest, sample.uppercased(), "MV2-" + digest, sample + "0", String(sample.dropLast()),
    "MV1-" + digest.dropLast() + "/", sample + "\n" + sample, sample + "\u{202E}",
  ] {
    #expect(throws: Failure.self) { try VaultReference(input) }
  }
}

@Test func vaultCiphertextMatchesPortableReferenceAndRejectsReplacement() async throws {
  let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(
    path: UUID().uuidString, directoryHint: .isDirectory)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let empty = root.appending(path: String(repeating: "a", count: 26), directoryHint: .isDirectory)
  let file = root.appending(path: String(repeating: "b", count: 27))
  let large = root.appending(path: String(repeating: "c", count: 28))
  try Data(0..<64).write(to: large, options: .withoutOverwriting)
  try fm.createDirectory(at: empty, withIntermediateDirectories: false)
  try Data("whole".utf8).write(to: file, options: .withoutOverwriting)
  let folder = try await LocalCopyFolder.inspect(root)
  func current() throws -> VaultCiphertext {
    let tree = try VaultInventory(
      root, at: folder.handle, root: folder.node, kind: .encrypted, allowFinder: true)
    return try VaultCiphertext(root, folder: folder, inventory: tree)
  }
  let frozen = try current()
  let fixed = "MV1-e79290e1279f2c8d382e3570116a353be031bab5a8a61ebc46f1a9a9bf4a957a"
  try #require(frozen.reference.text == fixed)
  try Data([1]).write(to: root.appending(path: ".DS_Store"), options: .withoutOverwriting)
  try #require(try current().reference == frozen.reference)
  try Data("whole".utf8).write(to: file, options: .atomic)
  #expect(throws: Failure.self) { try frozen.check() }
  try #require(try current().reference == frozen.reference)
  try Data("other".utf8).write(to: file, options: .atomic)
  try #require(try current().reference != frozen.reference)
  try fm.removeItem(at: file)
  try fm.createSymbolicLink(at: file, withDestinationURL: large)
  #expect(throws: Failure.self) { try current() }
}
