import Foundation
import Testing

@testable import MountCore

@Test func nativeShares() throws {
  var p = Profile()
  p.name = "Shared"
  p.host = "server.local"
  p.user = "person"
  p.kind = .smb
  p.port = 445
  p.root = "My Documents"
  #expect(try p.shareURL().absoluteString == "smb://server.local/My%20Documents")
  p.smbGuest = true
  let guest = try ConnectionTemplate.read(ConnectionTemplate(p).encoded()).profile
  #expect(guest.smbGuest == true && guest.user.isEmpty)
  #expect(try guest.shareURL().user == nil && guest.shareURL().password == nil)
  p.smbGuest = nil
  p.root = "data/users"
  #expect(throws: Failure.self) { try p.shareURL() }
  p.kind = .nfs
  p.port = 2049
  #expect(try p.shareURL().absoluteString == "nfs://server.local/data/users")
  p.port = 32049
  p.root = "data:/test?#"
  let custom = try p.shareURL()
  #expect(custom.path == "/data:/test?#")
  #expect(custom.port == 32049 && custom.query == "options=port:32049")
  p.nfsMountPort = 38113
  #expect(try p.shareURL().query == "options=port:32049,mountport:38113,vers:3,tcp")
  p.root = "/"
  #expect(try p.shareURL().path == "/")
  let template = try ConnectionTemplate(p).encoded()
  let restored = try ConnectionTemplate.read(template).profile
  #expect(try restored.shareURL() == p.shareURL())
  #expect(restored.readOnly)
  for port in [0, -1, 65536, Int.max] {
    p.nfsMountPort = port
    #expect(throws: Failure.self) { try p.shareURL() }
    #expect(throws: Failure.self) { try ConnectionTemplate.read(ConnectionTemplate(p).encoded()) }
  }
  p.nfsMountPort = nil
  p.root = ""
  #expect(throws: Failure.self) { try p.shareURL() }
  p.root = "../invalid"
  #expect(throws: Failure.self) { try p.shareURL() }
  for kind in [Provider.smb, .nfs] {
    p.kind = kind
    p.port = 2049
    p.root = "Ação 1 #%"
    p.readOnly = true
    #expect(try p.shareURL().path == "/Ação 1 #%")
    #expect(try p.shareURL().user == nil)
    #expect(throws: Failure.self) { try Storage(Account(p)) }
    p.port = 0
    #expect(throws: Failure.self) { try Storage(Account(p)) }
    #expect(throws: Failure.self) { try p.shareURL() }
  }
  p.kind = .drive
  p.root = ""
  p.host = ":local:"
  #expect(throws: Failure.self) { try p.validate() }
}

@Test(
  .enabled(
    if: ProcessInfo.processInfo.environment["MOUNTLY_RCLONE"] != nil
      && ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
func rcloneFixture() async throws {
  let env = ProcessInfo.processInfo.environment
  let binary = URL(filePath: try #require(env["MOUNTLY_RCLONE"]))
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",")
  let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: config) }
  try Data(
    """
    [fixture]
    type = webdav
    url = http://127.0.0.1:\(ports[2])/
    vendor = other
    [cloud]
    type = drive
    [testbox]
    type = dropbox
    [testms]
    type = onedrive
    """.utf8
  ).write(to: config)
  var p = Profile()
  p.name = "Demo"
  for (kind, remote) in [(Provider.drive, "cloud"), (.dropbox, "testbox"), (.onedrive, "testms")] {
    p.kind = kind
    p.host = remote
    p.readOnly = false
    #expect(!p.canWrite)
    let storage = try Storage(Account(p))
    await #expect(throws: Failure.self) { try await storage.apply(.delete, to: "unavailable.txt") }
    try Rclone(profile: p, binary: binary, config: config).verify()
  }
  p.host = "fixture"
  let client = try Rclone(profile: p, binary: binary, config: config)
  #expect(throws: Failure.self) { try client.verify() }
  let file = try #require(try client.list("").first { $0.name == "Ação 1.txt" })
  #expect(file.size == 16)
  #expect(try client.read(file.name, at: 5, count: 4) == Data("5678".utf8))
  #expect(throws: Failure.self) { try client.read(file.name, at: 15, count: 8) }
  #expect(throws: Failure.self) { try client.read("absent-rclone.bin", at: 0, count: 1) }
  let remote = try #require(try client.list("").first { $0.name == "stream.bin" })
  let lane = BulkReader()
  let pipe = try #require(
    lane.start(
      account: Account(p), path: remote.name, entry: remote, range: 37..<(remote.size - 19),
      cloud: client))
  defer { pipe.cancel() }
  var pos = 37
  for try await data in pipe.stream {
    #expect(data.first == UInt8(truncatingIfNeeded: pos))
    pos += data.count
    pipe.acknowledge(data)
  }
  #expect(pos == remote.size - 19)
  #expect(lane.totals.0 == 1)
}
