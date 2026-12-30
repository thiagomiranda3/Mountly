import Foundation
import Testing

@testable import MountCore

@Test func helperInputIsBoundedAndEndsWithEOF() throws {
  let cat = URL(filePath: "/bin/cat")
  let input = Data((0..<512).map { UInt8(truncatingIfNeeded: $0) })
  #expect(try Helper.run(cat, [], limit: 512, timeout: 3, standardInput: input) == input)
  #expect(try Helper.run(cat, [], limit: 512, timeout: 3).isEmpty)
  #expect(throws: Failure.self) {
    _ = try Helper.run(cat, [], limit: 512, timeout: 3, standardInput: input + Data([1]))
  }
  #expect(throws: Failure.self) {
    _ = try Helper.run(cat, [], limit: 511, timeout: 3, standardInput: input)
  }
}

@Test func helperInputIsPrivateToEachChild() async throws {
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 0..<12 {
      group.addTask {
        let data = Data("sample-\(i)-\(UUID().uuidString)\n".utf8)
        let output = try Helper.run(
          URL(filePath: "/bin/sh"),
          ["-c", #"test "$#" -eq 0 && /usr/bin/env && /bin/cat"#],
          limit: 16384, timeout: 4, cancellable: true, standardInput: data)
        #expect(output.suffix(data.count) == data)
        #expect(output.dropLast(data.count).range(of: data) == nil)
      }
    }
    try await group.waitForAll()
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil))
func helperInputUnlocksOnlyTheNewRcloneConfig() throws {
  let binary = URL(filePath: try #require(ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"]))
  let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(
    at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: base) }
  let file = base.appending(path: "test.conf")
  try Data().write(to: file, options: .withoutOverwriting)
  let password = Data((UUID().uuidString + "\n").utf8)
  func query(_ args: [String], using key: Data) throws -> Data {
    try Helper.run(
      binary,
      ["--config", file.path, "--password-command", "/bin/cat", "--ask-password=false"] + args,
      env: ["HOME": base.path], limit: 32768, timeout: 5, cancellable: true, standardInput: key)
  }
  _ = try query(["config", "encryption", "set"], using: password)
  _ = try query(["config", "create", "MountlyPrivate", "local", "--no-output"], using: password)
  let data = try Data(contentsOf: file)
  #expect(data.range(of: Data("RCLONE_ENCRYPT_V0:".utf8)) != nil)
  #expect(data.range(of: Data("MountlyPrivate".utf8)) == nil)
  #expect(data.range(of: password) == nil)
  let list = ["listremotes", "--json"]
  #expect(throws: Failure.self) {
    _ = try query(list, using: Data("different-key\n".utf8))
  }
  #expect(try query(list, using: password).range(of: Data("MountlyPrivate".utf8)) != nil)
  #expect(try Data(contentsOf: file) == data)
}
