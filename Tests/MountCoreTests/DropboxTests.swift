import Foundation
import Testing

@testable import MountCore

private let publicExample = "exampleAppKey123"
private let sampleID = "dbid:Example-dummy_12345"
private let sampleRevision = "a1c10ce0dd78"
private func draft() -> Account {
  var profile = Profile()
  profile.kind = .dropbox
  profile.name = "Example"
  return Account(profile)
}

private func access(
  _ profile: Profile, api: DropboxAPI = .service, key: String = publicExample,
  id: String = sampleID, refresh: String = "sample-refresh"
) -> DropboxAccess {
  let identity = CloudIdentity(
    provider: .dropbox, subject: id, address: "info@example.invalid", drive: nil, appKey: key)
  return DropboxAccess(owner: profile.id, identity: identity, refresh: refresh, api: api)
}

#if DEBUG
  @Test func dropboxConsentIsScopedRandomAndSingleUse() async throws {
    let account = draft()
    #expect(account.maySignIn && !account.profile.kind.supportsRcloneLogin)
    #expect(throws: Failure.self) { _ = try CloudApproval.parameters(account.profile) }
    var challenges = Set<String>()
    for _ in 0..<8 {
      let authorization = try DropboxLogin(for: account, appKey: publicExample)
      let url = try #require(
        URLComponents(url: authorization.authorizationURL, resolvingAgainstBaseURL: false))
      #expect(
        url.scheme == "https" && url.host == "www.dropbox.com" && url.path == "/oauth2/authorize")
      let fields = Dictionary(
        uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
      #expect(fields.count == 6)
      #expect(fields["client_id"] == publicExample)
      #expect(fields["scope"] == "account_info.read files.metadata.read files.content.read")
      #expect(fields["response_type"] == "code" && fields["token_access_type"] == "offline")
      #expect(fields["code_challenge_method"] == "S256")
      let challenge = try #require(fields["code_challenge"])
      #expect(challenge.utf8.count == 43 && challenges.insert(challenge).inserted)
      #expect(!String(reflecting: authorization).contains(publicExample))
      authorization.cancel()
      await #expect(throws: CancellationError.self) {
        _ = try await authorization.finish("entry", for: account, api: .loopback(1))
      }
    }
    let expired = try DropboxLogin(for: account, appKey: publicExample)
    await #expect(throws: Failure.self) {
      _ = try await expired.finish(
        "entry", for: account, api: .loopback(1), now: .now + .seconds(601))
    }
    let candidate = try DropboxLogin(for: account, appKey: publicExample)
    await #expect(throws: Failure.self) {
      _ = try await candidate.finish("https://example.invalid/", for: account, api: .loopback(1))
    }
    do {
      _ = try await candidate.finish("another", for: account, api: .loopback(1))
      Issue.record("Second exchange allowed")
    } catch let issue as Failure { #expect(issue.message == CloudIdentity.unverified.message) }
    for key in [
      "tiny", "key!#invalid", "example\r\nkey", "https://example.invalid", "example key 012",
      String(repeating: "x", count: 65),
    ] {
      #expect(throws: Failure.self) { _ = try DropboxLogin(for: account, appKey: key) }
    }
    var external = draft()
    external.profile.host = "Configured"
    #expect(!external.maySignIn)
    #expect(throws: Failure.self) { _ = try DropboxLogin(for: external, appKey: publicExample) }
  }

#endif

@Test func dropboxRejectsExtraScopesAndUntrustedResponses() throws {
  let good: [String: Any] = [
    "access_token": "example-value", "token_type": "bearer", "account_id": sampleID,
    "refresh_token": "sample-refresh", "expires_in": 14400,
    "scope": "files.content.read account_info.read files.metadata.read",
  ]
  func grant(_ fields: [String: Any], initial: Bool = true) throws -> DropboxGrant {
    try DropboxGrant(
      JSONSerialization.data(withJSONObject: good.merging(fields) { _, new in new }),
      initial: initial)
  }
  let base = try grant([:])
  #expect(base.subject == sampleID && base.refresh == "sample-refresh")
  #expect(!String(reflecting: base).contains("example-value"))
  #expect(!String(reflecting: base.lease).contains("example-value"))
  let none = NSNull()
  for fields: [String: Any] in [
    ["scope": none], ["scope": "files.content.read"],
    ["scope": DropboxLogin.scopes + " files.content.write"],
    ["scope": DropboxLogin.scopes + " account_info.read"], ["expires_in": 0], ["expires_in": -1],
    ["expires_in": Int.max],
    ["access_token": "invalid\nfield"], ["token_type": "Basic"], ["refresh_token": none],
    ["refresh_token": ""],
    ["account_id": none],
  ] {
    #expect(throws: Failure.self) { _ = try grant(fields) }
  }
  #expect(
    try grant(["scope": none, "account_id": none, "refresh_token": none], initial: false).subject
      == nil)
  #expect(throws: Failure.self) { _ = try grant(["scope": "files.content.write"], initial: false) }
}

@Test func dropboxPrivateAccessCannotBecomeAnExternalRemote() throws {
  let pending = draft()
  let privateAccess = access(pending.profile)
  let approval = try CloudApproval(pending, dropbox: privateAccess)
  let account = try approval.confirming(pending)
  #expect(
    account.profile.readOnly && !account.profile.canWrite && account.secret.isEmpty
      && account.token.isEmpty)
  #expect(try account.checkedConfiguration() == nil)
  #expect(throws: Failure.self) {
    _ = try Rclone(account: account, binary: URL(filePath: "/usr/bin/false"))
  }
  let profileData = try JSONEncoder().encode(account.profile)
  let template = try ConnectionTemplate(account.profile).encoded()
  let archive = try JSONEncoder().encode(
    SettingsArchive.Connection(account.profile, favorites: [], includeNetworks: false))
  for value in [publicExample, sampleID, "info@example.invalid", "sample-refresh", "dropboxAccess"]
  {
    for record in [profileData, template, archive] {
      #expect(record.range(of: Data(value.utf8)) == nil)
    }
    #expect(!String(reflecting: privateAccess).contains(value))
  }
  var written = Data()
  try account.saveCredentials { bytes, id in
    #expect(id == account.profile.id)
    written = bytes
  }
  let saved = try JSONDecoder().decode(Account.self, from: written)
  try saved.checkCloudReplacement(of: account)
  #expect(saved.cloudAddress == "info@example.invalid" && saved.dropboxAppKey == publicExample)
  var child = saved
  child.detachCloudSubfolder()
  #expect(child.requiredCloudAddress == saved.cloudAddress && child.dropboxAccess == nil)
  #expect(throws: Failure.self) { _ = try child.checkedConfiguration() }
  for change in ["id", "provider", "no-login", "owner", "write", "credential", "host", "editing"] {
    var broken = account
    switch change {
    case "id": broken.profile.id = UUID()
    case "provider": broken.profile.kind = .onedrive
    case "no-login": broken.profile.browserLogin = nil
    case "owner": broken.dropboxAccess = access(draft().profile)
    case "write": broken.profile.readOnly = false
    case "host": broken.profile.host = "External"
    case "editing": broken.profile.localEdits = true
    default: broken.dropboxAccess = nil
    }
    #expect(throws: Failure.self) { _ = try broken.checkedConfiguration() }
    #expect(throws: Failure.self) { _ = try Remote(broken).cloud() }
    #expect(throws: Failure.self) {
      try broken.saveCredentials { _, _ in Issue.record("Saved broken identity") }
    }
  }
  for changed in [
    access(account.profile, key: "anotherAppKey123"), access(account.profile, id: sampleID + "2"),
  ] {
    #expect(throws: Failure.self) { _ = try CloudApproval(saved, dropbox: changed) }
    #expect(throws: Failure.self) { _ = try CloudApproval(child, dropbox: changed) }
  }
}

@Test func dropboxDigestIsIndependentOfNetworkChunks() throws {
  // Independent hashlib reference values around the 4 MiB boundary.
  let examples = [
    (0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
    (1, "1cd6ef71e6e0ff46ad2609d403dc3fee244417089aa4461245a4e4fe23a55e42"),
    (4_194_303, "647c8627d70f7a7d13ce96b1e7710a771a55d41a62c3da490d92e56044d311fa"),
    (4_194_304, "d4d63bac5b866c71620185392a8a6218ac1092454a2d16f820363b69852befa3"),
    (4_194_305, "8f553da8d00d0bf509d8470e242888be33019c20c0544811f5b2b89e98360b92"),
    (8_388_617, "61491ec8d78b6bb25abd762a9b3aacfd9c22299d7bafb1091de783c4c852be83"),
  ]
  let chunk = Data(repeating: 65, count: 123457)
  for (size, expected) in examples {
    var digest = DropboxDigest()
    chunk.withUnsafeBytes { bytes in
      var left = size
      while left > 0 {
        let n = min(left, bytes.count)
        digest.append(UnsafeRawBufferPointer(rebasing: bytes.prefix(n)))
        left -= n
      }
    }
    let result = digest.finish()
    #expect(expected == result)
    let version = try DropboxVersion(revision: sampleRevision, contentHash: expected)
    let entry = Entry(name: "sample", size: Int64(size), etag: version.validator)
    #expect(try DropboxVersion(entry) == version)
    #expect(entry.versioned && version.argument == #"{"path":"rev:a1c10ce0dd78"}"#)
  }
  for revision in ["", "123", "wrong\nname", "\"abcdefghijk", "id:0123456789"] {
    #expect(throws: Failure.self) { _ = try DropboxVersion(revision: revision, contentHash: nil) }
  }
}

#if DEBUG
  private struct Peer: Sendable {
    let service: DropboxAPI

    init() throws {
      let port = try #require(
        ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FIXTURE"].flatMap(UInt16.init))
      service = .loopback(port)
    }

    func start(_ mode: String) async throws -> Account {
      let account = draft()
      let auth = try DropboxLogin(for: account, appKey: publicExample)
      let url = try #require(
        URLComponents(url: auth.authorizationURL, resolvingAgainstBaseURL: false))
      let challenge = try #require(url.queryItems?.first { $0.name == "code_challenge" }?.value)
      let approved = try await auth.finish(mode + "|" + challenge, for: account, api: service)
      return try approved.confirming(account)
    }

    func saved(_ mode: String) throws -> Account {
      let account = draft()
      let login = access(account.profile, api: service, refresh: "refresh-" + mode)
      return try CloudApproval(account, dropbox: login).confirming(account)
    }

    static func listing(_ account: Account) async throws -> [Entry] {
      try await RecoveryIO.readCopy(on: RecoveryIO.files) { try Remote(account).list("") }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FIXTURE"] != nil))
  func dropboxLaboratoryLoginAndRenewal() async throws {
    let peer = try Peer()
    for caseName in ["invalid", "excess", "unverified", "other"] {
      await #expect(throws: Failure.self) { _ = try await peer.start(caseName) }
    }
    let exchange = Task { try await peer.start("cancel") }
    try await Task.sleep(for: .milliseconds(85))
    exchange.cancel()
    await #expect(throws: CancellationError.self) { _ = try await exchange.value }
    let expired = try await peer.start("expired")
    #expect(try await Peer.listing(expired).count == 2)
    for (mode, status) in [
      ("denied", 403), ("throttle", 429), ("redirect", 502), ("always401", 401),
    ] {
      let pending = try await peer.start(mode)
      do {
        _ = try await Peer.listing(pending)
        Issue.record("Unexpected successful listing")
      } catch let issue as Failure {
        #expect(issue.status == status && !issue.message.contains("fake-private-value"))
      }
    }
    for mode in ["broken", "repeat"] {
      let pending = try await peer.start(mode)
      await #expect(throws: Failure.self) { _ = try await Peer.listing(pending) }
    }
    let revoked = try peer.saved("revoked")
    for _ in 0..<2 { await #expect(throws: Failure.self) { _ = try await Peer.listing(revoked) } }
    for mode in ["broader", "other"] {
      let pending = try peer.saved(mode)
      await #expect(throws: Failure.self) { _ = try await Peer.listing(pending) }
    }
    let simultaneous = try peer.saved("race")
    let total = try await withThrowingTaskGroup(of: Int.self) { group in
      for _ in 0..<8 { group.addTask { try await Peer.listing(simultaneous).count } }
      var sum = 0
      for try await n in group { sum += n }
      return sum
    }
    #expect(total == 16)
    print(
      "PASS Dropbox bare consent, cancellation, identity, error redaction and eight readers sharing one renewal"
    )
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FIXTURE"] != nil))
  func dropboxLaboratoryPinnedRangesAndConcurrentBrowsing() async throws {
    let peer = try Peer()
    let account = try await peer.start("ok")
    let entries = try await Peer.listing(account)
    #expect(entries.count == 2 && entries.last?.directory == true)
    let entry = try #require(entries.first)
    let size = (5 << 20) + 17
    #expect(entry.versioned && entry.size == size && entry.name == "Data.bin")
    let expected = Data(repeatingSequenceForDropbox: size)
    let remote = Remote(account)
    #expect(
      try remote.read(entry.name, entry: entry, at: 33, count: 5000)
        == expected.subdata(in: 33..<5033))
    let retry = try await peer.start("read401")
    #expect(
      try Remote(retry).read(entry.name, entry: entry, at: 1, count: 55)
        == expected.subdata(in: 1..<56))
    let bytes = try remote.read(entry.name, entry: entry, at: 0, count: size)
    #expect(bytes.count == size && bytes.elementsEqual(expected))
    for mode in [
      "missing", "wronghash", "revision", "wrongsize", "ignored", "wrongstart", "truncate",
      "encoded", "doublecoding",
      "duplicate", "corrupt",
    ] {
      let test = try await peer.start(mode)
      let client = try DropboxReader(test)
      let full = mode == "corrupt"
      let start: Int64 = full ? 0 : 23
      let count: Int = full ? size : 3072
      #expect(throws: Failure.self) {
        _ = try client.read(entry.name, entry: entry, at: start, count: count, session: nil)
      }
      let lane = BulkReader()
      let ticket = try #require(
        lane.start(
          account: test, path: entry.name, entry: entry, range: start..<(start + Int64(count)),
          cloud: client))
      var received = 0
      do {
        for try await part in ticket.stream {
          received += part.count
          ticket.acknowledge(part)
        }
        Issue.record("Invalid response completed for \(mode)")
      } catch {
        #expect(error is Failure)
        #expect(received < count)
        if !full { #expect(received == 0) }
      }
      ticket.cancel()
    }

    let browsing = try await peer.start("browse")
    let cloud = try DropboxReader(browsing)
    let lane = BulkReader()
    let ticket = try #require(
      lane.start(
        account: browsing, path: entry.name, entry: entry, range: 0..<entry.size, cloud: cloud))
    defer { ticket.cancel() }
    // The server waits for this listing before it releases the first byte.
    let names = try cloud.list("", remaining: nil, session: nil)
    #expect(names == entries)
    var position = 0
    for try await part in ticket.stream {
      let end = position + part.count
      #expect(end <= size && part.elementsEqual(expected[position..<end]))
      position = end
      ticket.acknowledge(part)
    }
    #expect(position == size)
    try await account.revokeDropbox()
    await #expect(throws: Failure.self) { _ = try await Peer.listing(account) }
    print(
      "PASS Dropbox versions, whole-file checksum, guarded ranges, concurrent navigation and explicit revoke"
    )
  }

  extension Data {
    fileprivate init(repeatingSequenceForDropbox count: Int) {
      self.init(capacity: count)
      let block = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0) })
      while self.count < count { append(block.prefix(count - self.count)) }
    }
  }
#endif

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FIXTURE"] != nil))
  func dropboxLaboratoryManagedCopy() async throws {
    let peer = try Peer()
    let expected = Data(repeatingSequenceForDropbox: (5 << 20) + 17)
    for mode in ["splitgood", "splitbad", "disconnect", "resetsession"] {
      let storage = try await Storage(peer.start(mode))
      let control = DownloadControl()
      let fm = FileManager.default
      let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
      try fm.createDirectory(at: base, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: base) }
      let destination = base.appending(path: "Data.bin")
      let neighbor = base.appending(path: "original.bin")
      let untouched = Data("original".utf8)
      try untouched.write(to: neighbor)
      control.copyProbe = { [weak control] offset in
        guard let control, control.pauseSequence == 0, offset < expected.count else { return nil }
        if mode == "resetsession" {
          storage.resetSession()
        } else if mode.hasPrefix("split") {
          control.pause()
          Task {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while control.parkedCount == 0 && ContinuousClock.now < deadline {
              try? await Task.sleep(for: .milliseconds(5))
            }
            control.resume()
          }
        }
        return nil
      }
      var failure: Error?
      do {
        try await storage.download(
          "Data.bin", to: destination, control: control, batchEntry: nil, verifiedCopy: true
        ) { _, _ in }
      } catch { failure = error }
      if mode == "splitgood" {
        if let failure { throw failure }
        #expect(try Data(contentsOf: destination) == expected)
      } else {
        let error = try #require(failure)
        if mode == "splitbad" {
          #expect((error as? Failure)?.status == DropboxHTTP.changed.status)
        }
        #expect(!fm.fileExists(atPath: destination.path))
      }
      if mode.hasPrefix("split") { #expect(control.pauseSequence == 1) }
      #expect(try Data(contentsOf: neighbor) == untouched)
      let contents = try fm.contentsOfDirectory(atPath: base.path).sorted()
      #expect(contents == (mode == "splitgood" ? ["Data.bin", "original.bin"] : ["original.bin"]))
    }
    print("PASS Dropbox managed pause, altered range, disconnect and expired session")
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_FIXTURE"] != nil))
  func dropboxLaboratoryFinderReadOnly() async throws {
    let peer = try Peer()
    var account = try await peer.start("finder")
    account.profile.name = "Cloud-" + String(account.profile.id.uuidString.prefix(8))
    account.profile.localDisk = false
    let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: base) }
    let network = try await NetworkVolume(Storage(account), logs: base.appending(path: "logs"))
    defer { network.stop() }
    let file = "Data.bin"
    let head = try await network.call("HEAD", file, [:])
    let check = try #require(head["ETag"])
    let expected = Data(repeatingSequenceForDropbox: (5 << 20) + 17)
    let range = try await network.call("GET", file, ["Range": "bytes=131-715", "If-Match": check])
    #expect(range.status == 206 && range.data.elementsEqual(expected[131..<716]))
    let stale = try await network.call("GET", file, ["If-Match": "\"other\""])
    #expect(stale.status == 412)
    for method in ["PUT", "DELETE", "MOVE"] {
      let target = network.root.appendingPathComponent("target.bin").absoluteString
      let reply = try await network.call(
        method, file, method == "MOVE" ? ["Destination": target] : [:],
        data: method == "PUT" ? Data("replacement".utf8) : nil)
      #expect([403, 405].contains(reply.status))
    }
    let whole = try await network.call("GET", file, [:])
    #expect(whole.status == 200 && whole.data.elementsEqual(expected))
    try await network.checkCloudContinuation(file, original: expected, offset: 131_071)
    print("PASS Dropbox Finder listener, conditional reads, range bytes and write refusal")
    guard ProcessInfo.processInfo.environment["MOUNTLY_DROPBOX_MOUNTED"] == "1" else { return }
    account.profile.localDisk = true
    account.profile.hideLocalDisk = true
    let bridge = try await Bridge.local(Storage(account))
    defer { bridge.stop() }
    let disk = try await Mount.attach(bridge)
    do {
      let properties = try disk.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey])
      #expect(properties.volumeIsLocal == true && properties.volumeIsReadOnly == true)
      let target = base.appending(path: "received.bin")
      try FileManager.default.copyItem(at: disk.appending(path: file), to: target)
      let data = try Data(contentsOf: target, options: .mappedIfSafe)
      #expect(data.count == expected.count && data.elementsEqual(expected))
      print("PASS Dropbox mounted hidden local disk, independent copy", data.count, "bytes")
    } catch { Issue.record(error) }
    try await Mount.ejectImage(disk, owner: bridge)
    bridge.finishUnmount()
  }
#endif
