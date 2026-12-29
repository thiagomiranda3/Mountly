import Foundation
import Testing

@testable import MountCore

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
      for index in 30...38 {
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
        let empty = [32, 37].contains(index)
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
          if index <= 32 || index == 36 { await peer.move() }
          if index == 37 {
            control.observeFolderVerification { state in
              state.pause()
              Task {
                await peer.move()
                state.resume()
              }
            }
          }
          try await delivery.run(control: control) { done, total in
            if ((index == 33 || index == 38) && done == 0) || (index == 35 && done == total) {
              await peer.move()
            }
          }
          #expect(index == 36, "Unexpected delivery \(context)")
        } catch let failure as Failure {
          #expect(index != 36 && [404, 412].contains(failure.status), "\(context) \(failure)")
        }
        let expected = (35...37).contains(index) ? 1 : 0
        #expect(dest.transportHealth.operations["PUT", default: 0] == expected, "\(context)")
      }
    }
  }
#endif
