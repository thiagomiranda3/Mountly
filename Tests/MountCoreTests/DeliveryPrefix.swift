import Foundation
import Testing

@testable import MountCore

@Test func deliveryChecksLiveKeysInPrefix() throws {
  func probe(_ body: String) throws {
    let xml =
      "<ListBucketResult><Prefix>café/</Prefix>" + body
      + "<IsTruncated>false</IsTruncated></ListBucketResult>"
    _ = try Listing.s3(Data(xml.utf8), prefix: "café/", requirePrefix: true, limit: 1, flat: true)
  }
  try probe("<Contents><Key>café/</Key><Size>0</Size></Contents>")
  try probe("<Contents><Key>café/a/b</Key><Size>23</Size></Contents>")
  for invalid in [
    "", "<Contents><Key>café/</Key><Size>1</Size></Contents>",
    "<CommonPrefixes><Prefix>café/empty/</Prefix></CommonPrefixes>",
    "<Contents><Key>cafe\u{301}/other</Key><Size>1</Size></Contents>",
    "<Delimiter>/</Delimiter><Contents><Key>café/</Key><Size>0</Size></Contents>",
  ] {
    #expect(throws: Failure.self) { try probe(invalid) }
  }
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_NAME_RACE"] == "delivery"))
  func deliveryPrefixChanges() async throws {
    let env = ProcessInfo.processInfo.environment
    let gate = URL(
      filePath: try #require(env["MOUNTLY_SPELLING_GATE"]), directoryHint: .isDirectory)
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    for (kind, port) in zip(fixtureProviders, ports) where kind != .s3 {
      var p = Profile()
      p.name = "Sender"
      p.kind = kind
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      p.allowPlain = true
      p.root = "DeliveryChecks"
      let source = try Storage(Account(p, secret: "test-only"))
      for index in 30...(env["MOUNTLY_MARKER_VERSIONS"] == "1" ? 44 : 43) {
        var target = Profile()
        target.name = "Destination"
        target.kind = .s3
        target.host = "127.0.0.1"
        target.user = "fixture"
        target.bucket = "mountly-test"
        target.root = "delivery-checks/\(kind.rawValue)/\(index)"
        target.allowPlain = true
        target.readOnly = false
        target.port = ports[3]
        let account = Account(target, secret: "test-only")
        let peer = SpellingPeer(gate.appendingPathComponent("\(kind.rawValue)-\(index)"))
        let batch = [31, 35].contains(index)
        let empty = [32, 37].contains(index) || index >= 39
        let path = empty ? "source/empty" : batch ? "source" : "source/proof.txt"
        let name = index == 36 ? "cafe\u{301}/inbox" : "café/inbox"
        let context = "\(kind.rawValue) \(index)"
        func review(_ dest: Storage) async throws -> S3Delivery {
          try await S3Delivery.review(
            source, path: path, folder: batch || empty, to: dest, target: name, base: root)
        }
        if index == 34 {
          let dest = try Storage(account)
          try await dest.interceptPublication { _ in throw Failure("Disconnected", 502) }
          let first = try await review(dest)
          await #expect(throws: Failure.self) {
            try await first.run(control: DownloadControl()) { _, _ in }
          }
          await peer.move()
        }
        let dest = try Storage(account)
        let control = DownloadControl()
        do {
          let delivery = try await review(dest)
          if index == 34 { #expect(delivery.resuming) }
          let interrupted = index == 41 || index == 42
          if index <= 32 || index == 36 || interrupted { await peer.move() }
          if interrupted {
            let zero = root.appendingPathComponent("empty")
            try Data().write(to: zero)
            try await dest.interceptPublication { key in
              if index == 42 {
                try Remote(account).call(
                  account.profile.url(key, directory: true),
                  headers: ["If-None-Match: *"], upload: zero)
              }
              throw Failure("Lost connection", 502)
            }
          }
          if [37, 39, 40, 44].contains(index) {
            control.observeFolderVerification { state in
              state.pause()
              Task {
                await peer.move()
                state.resume()
              }
            }
          }
          try await delivery.run(control: control) { done, total in
            if ([33, 38, 43].contains(index) && done == 0) || (index == 35 && done == total) {
              await peer.move()
            }
          }
          #expect(index == 36, "Unexpected delivery \(context)")
        } catch let failure as Failure {
          var allowed = [41, 42].contains(index) ? [502] : [404, 412]
          if env["MOUNTLY_MARKER_VERSIONS"] == "1", index <= 35 {
            // A stale prefix beside the newly created equivalent name is
            // rejected even earlier by the directory ambiguity check.
            allowed.append(409)
          }
          #expect(index != 36 && allowed.contains(failure.status), "\(context) \(failure)")
        }
        if empty && index >= 37 {
          let reopened = try Storage(account)
          let again = try await review(reopened)
          #expect(again.resuming, "\(context)")
          if index == 42 {
            try await again.run(control: DownloadControl()) { _, _ in }
          } else {
            await #expect(throws: Failure.self) {
              try await again.run(control: DownloadControl()) { _, _ in }
            }
          }
          #expect(reopened.transportHealth.operations["PUT", default: 0] == 0, "\(context)")
        }
        let expected = [35, 36, 37, 39, 40, 44].contains(index) ? 1 : 0
        #expect(dest.transportHealth.operations["PUT", default: 0] == expected, "\(context)")
      }
    }
  }
#endif
