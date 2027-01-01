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
    // Only a valid AppleDouble under the matching sidecar name should
    // point a failed continuation at the document shown in Finder.
    let name = service == .dropbox ? "Test.bin" : "._Test.bin"
    let attributes = service == .drive
    var original = Data(repeating: 0xD5, count: 98_307)
    if service != .onedrive {
      let header = checkpointSample()
      original.replaceSubrange(0..<header.count, with: header)
      withUnsafeBytes(of: UInt32(original.count - 3810).bigEndian) {
        original.replaceSubrange(46..<50, with: $0)
      }
    }
    let script = #"""
      #!/bin/sh
      set -eu
      cd "$(dirname "$0")"
      case "$*" in
        *"listremotes --json --exact --name sample")
          printf '%s' '[{"name":"sample","type":"\#(kind)"}]';;
        *"lsjson --no-mimetype sample:")
          if [ -f missing ]; then printf '[]'; exit 0; fi
          if [ -f newer ]; then
            printf '%s' '[{"Name":"\#(name)","IsDir":false,"Size":\#(original.count),"ModTime":"2025-09-02T09:00:01Z"}]'
            exit 0
          fi
          printf '%s' '[{"Name":"\#(name)","IsDir":false,"Size":\#(original.count),"ModTime":"2025-09-02T09:00:00Z"}]';;
        *"cat --offset 0 --count \#(original.count) --buffer-size 128K sample:\#(name)")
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
      name, original: original, offset: 81_929)
    var changed = original
    changed[18] ^= 1
    try changed.write(to: bytes, options: .atomic)
    let refusal = try await client.call("GET", name, headers)
    #expect(refusal.status == 412 && refusal.data.isEmpty)
    let warning = try #require(storage.readActivity.interruption)
    let visible = attributes ? "Test.bin" : name
    #expect(warning.attributes == attributes)
    #expect(warning.filename == visible && warning.matches(visible))
    #expect(!warning.matches("Other/" + visible))
    if attributes {
      storage.readActivity.dismiss(warning.id)
      // A peer can also change the date or delete the sidecar. These
      // failures occur before the download is started.
      try Data().write(to: root.appending(path: "newer"), options: .withoutOverwriting)
      let different = try await client.call("GET", name, headers)
      #expect(different.status == 412 && different.data.isEmpty)
      let changedDate = try #require(storage.readActivity.interruption)
      #expect(
        changedDate.attributes && changedDate.matches(visible) && changedDate.cause == .changed)
      storage.readActivity.dismiss(changedDate.id)
      try Data().write(to: root.appending(path: "missing"), options: .withoutOverwriting)
      let gone = try await client.call("GET", name, headers)
      #expect(gone.status == 404 && gone.data.isEmpty)
      let missing = try #require(storage.readActivity.interruption)
      #expect(missing.attributes && missing.matches(visible) && missing.cause == .missing)
      storage.readActivity.dismiss(missing.id)
      storage.resetSession()
      _ = try await client.call("GET", name, headers)
      #expect(storage.readActivity.interruption == nil)
    }
    let write = try await client.call("PUT", name, [:], data: original)
    #expect([403, 405].contains(write.status))
    #expect(try Data(contentsOf: bytes) == changed)
  }
#endif
