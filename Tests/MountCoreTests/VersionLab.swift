import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private struct LabStep: Decodable, Sendable {
    let op, source, target, text: String
    let client: Int
  }

  private func expectRefusal(_ operation: () async throws -> Void) async throws {
    do { try await operation() } catch is Failure { return }
    throw Failure("Unexpected success")
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LAB_PLAN"] != nil))
  func versionLaboratory() async throws {
    let env = ProcessInfo.processInfo.environment
    let url = URL(filePath: try #require(env["MOUNTLY_LAB_PLAN"]))
    let folder = url.deletingLastPathComponent()
    let steps = try JSONDecoder().decode([LabStep].self, from: Data(contentsOf: url))
    let port = try #require(
      env["MOUNTLY_TEST_PORTS"]?.split(separator: ",").dropFirst(3).first.flatMap { Int($0) })
    func client() throws -> Storage {
      var p = Profile()
      p.kind = .s3
      p.host = "127.0.0.1"
      p.port = port
      p.readOnly = false
      p.allowPlain = true
      p.user = "fixture"
      p.bucket = "mountly-version-lab"
      p.name = "Version lab"
      return try Storage(Account(p, secret: "test-only"))
    }
    var peers = try [client(), client()]
    let files = [folder.appendingPathComponent("a"), folder.appendingPathComponent("b")]
    var winners = [String: Int]()
    for (index, step) in steps.enumerated() {
      let actor = peers[step.client]
      let file = files[step.client]
      let name = step.source
      let note =
        "step=\(index) op=\(step.op) client=\(step.client) source=\(name) dest=\(step.target)"
      print(note)
      do {
        actor.refresh()
        let previous = try await actor.list("").first { $0.name == name }
        try Data((step.text + String(step.client)).utf8).write(to: file)
        switch step.op {
        case "create", "update":
          try await actor.apply(.put(file, previous), to: name)
        case "duel":
          for i in files.indices { try Data((step.text + String(i)).utf8).write(to: files[i]) }
          let outcomes = try await withThrowingTaskGroup(of: Int?.self) { group in
            for (i, peer) in peers.enumerated() {
              group.addTask {
                do {
                  try await peer.apply(.put(files[i], previous), to: name)
                  return i
                } catch let failure as Failure where failure.status == 412 { return nil }
              }
            }
            var results = [Int]()
            for try await outcome in group { if let outcome { results.append(outcome) } }
            return results
          }
          guard outcomes.count == 1 else { throw Failure("Expected a single writer") }
          winners[String(index)] = outcomes[0]
          print("winner=\(outcomes[0])")
        case "move": try await actor.apply(.move(step.target), to: name)
        case "copy": try await actor.apply(.copyS3(step.target, try #require(previous)), to: name)
        case "delete":
          try await actor.apply(.delete, to: name, ifMatch: try #require(previous).etag)
        case "stale":
          try await expectRefusal { try await actor.apply(.delete, to: name, ifMatch: "\"stale\"") }
        case "reopen":
          actor.resetSession()
          peers[step.client] = try client()
        case "reset":
          try await actor.interceptPublication { [weak actor] _ in actor?.resetSession() }
          try await expectRefusal { try await actor.apply(.put(file, previous), to: name) }
          try await actor.interceptPublication { _ in }
        case "full":
          try await expectRefusal {
            _ = try Journal(
              profile: actor.profile, path: name, size: Int64.max, version: "", base: folder)
          }
        case "damage":
          let expected = try fileDigest(file)
          try Data("changed".utf8).write(to: file)
          try await expectRefusal {
            try await actor.apply(.put(file, previous), to: name, expected: expected)
          }
        default: throw Failure("Unknown lab operation")
        }
      } catch {
        Issue.record(error, "\(note)")
        return
      }
    }
    try JSONEncoder().encode(winners).write(to: folder.appendingPathComponent("winners.json"))
  }
#endif
