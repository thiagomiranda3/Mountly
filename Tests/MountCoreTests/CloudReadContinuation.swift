#if DEBUG
  import Foundation
  import Testing
  @testable import MountCore

  extension NetworkVolume {
    /// A real WebDAVFS reopen asks for the suffix using only a date,
    /// including on read-only volumes without an opaque version.
    @discardableResult
    func checkCloudContinuation(_ path: String, original: Data, offset: Int) async throws
      -> [String: String]
    {
      var headers = ["User-Agent": "WebDAVFS/3.0.0"]
      let first = try await call("GET", path, headers)
      try #require(first.status == 200 && first.data == original)
      let modified = try #require(first["Last-Modified"])
      headers["If-Range"] = modified
      headers["Range"] = "bytes=\(offset)-"
      let result = try await call("GET", path, headers)
      print("CLOUD RESUME", bridge.storage.profile.kind.rawValue, result.status, result.data.count)
      #expect(result.status == 206)
      #expect(result["Content-Range"] == "bytes \(offset)-\(original.count-1)/\(original.count)")
      #expect(result.data.elementsEqual(original.dropFirst(offset)))
      return headers
    }
  }

  /// Script the read-only rclone CLI boundary. An independent writer
  /// changes the prefix without changing the listing, even its date.
  @Test(arguments: [Provider.drive, .onedrive, .dropbox])
  func nativeResumeOfUnversionedCloudReads(_ service: Provider) async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let manager = FileManager.default
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let tool = root.appending(path: "reader")
    let bytes = root.appending(path: "payload")
    let kind = try #require(service.rcloneType)
    let original = Data(repeating: 0xD5, count: 98_307)
    let script = #"""
      #!/bin/sh
      set -eu
      cd "$(dirname "$0")"
      case "$*" in
        *"listremotes --json --exact --name sample")
          printf '%s' '[{"name":"sample","type":"\#(kind)"}]';;
        *"lsjson --no-mimetype sample:")
          printf '%s' '[{"Name":"Test.bin","IsDir":false,"Size":\#(original.count),"ModTime":"2025-09-02T09:00:00Z"}]';;
        *"cat --offset 0 --count \#(original.count) --buffer-size 128K sample:Test.bin")
          exec /bin/cat payload;;
        *) exit 1;;
      esac
      """#
    try Data(script.utf8).write(to: tool, options: .withoutOverwriting)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
    try original.write(to: bytes, options: .withoutOverwriting)
    var p = Profile()
    p.name = "Cloud"
    p.host = "sample"
    p.kind = service
    var account = Account(p)
    account.fixtureRemote = try Rclone(profile: p, binary: tool)
    let storage = try Storage(account)
    let client = try await NetworkVolume(storage, logs: root.appending(path: "journal"))
    defer { client.stop() }
    let headers = try await client.checkCloudContinuation(
      "Test.bin", original: original, offset: 81_929)
    var changed = original
    changed[18] ^= 1
    try changed.write(to: bytes, options: .atomic)
    let refusal = try await client.call("GET", "Test.bin", headers)
    #expect(refusal.status == 412 && refusal.data.isEmpty)
    let write = try await client.call("PUT", "Test.bin", [:], data: original)
    #expect([403, 405].contains(write.status))
    #expect(try Data(contentsOf: bytes) == changed)
  }
#endif
