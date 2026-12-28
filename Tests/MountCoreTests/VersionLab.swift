import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private struct LabStep: Decodable, Sendable {
    let op, source, target, text: String
    let client: Int
  }

  private struct PeerGate {
    let root: URL
    let role: Int
    let step: Int

    func path(_ suffix: String, _ writer: Int) -> URL {
      root.appendingPathComponent("step-\(step)-\(writer)-" + suffix)
    }
    func signal(_ suffix: String, _ value: String = "ok") throws {
      try Data(value.utf8).write(to: path(suffix, role), options: .atomic)
    }
    func wait(_ suffix: String) async throws -> String {
      let peer = path(suffix, 1 - role)
      let deadline = ContinuousClock.now + .seconds(90)
      while !FileManager.default.fileExists(atPath: peer.path) {
        guard ContinuousClock.now < deadline,
          !FileManager.default.fileExists(atPath: root.appendingPathComponent("failed").path)
        else { throw Failure("Peer failed at step \(step)") }
        try await Task.sleep(for: .milliseconds(2))
      }
      return try String(contentsOf: peer, encoding: .utf8)
    }

    func collide(_ client: Storage, previous: Entry, action: LabStep) async throws {
      let deleting = action.op == "race-delete"
      let target = deleting ? action.source : action.target
      guard previous.versioned, deleting || !target.isEmpty else {
        throw Failure("Missing precondition")
      }
      try signal("reviewed", previous.etag)
      guard try await wait("reviewed") == previous.etag else {
        throw Failure("Peer reviewed another version")
      }
      if role != action.client {
        let payload = path("replacement", role)
        try Data((action.text + String(role)).utf8).write(to: payload)
        try await client.apply(.put(payload, deleting ? previous : nil), to: target)
        try signal("published")
        _ = try await wait("refused")
        return
      }
      _ = try await wait("published")
      do {
        switch action.op {
        case "race-delete":
          try await client.apply(.delete, to: action.source, ifMatch: previous.etag)
        case "race-copy":
          try await client.apply(.copyS3(target, previous), to: action.source)
        case "race-move":
          try await client.apply(.move(target), to: action.source, ifMatch: previous.etag)
        default: throw Failure("Unknown race")
        }
        throw Failure("A stale operation replaced the other writer")
      } catch let error as Failure where error.status == 412 {
        try signal("refused")
      }
    }

    func duel(_ client: Storage, previous: Entry?, action: LabStep) async throws -> Int {
      let body = Data((action.text + String(role)).utf8)
      let journal = try Journal(
        profile: client.profile, path: action.source, size: Int64(body.count),
        version: previous?.etag ?? "", base: root.appendingPathComponent("pending-\(step)-\(role)"))
      try body.write(to: journal.file)
      let digest = try fileDigest(journal.file)
      try journal.beginUpload(digest)
      // Both independent clients have read the same precondition before either publishes.
      let version = previous?.etag ?? "absent"
      try signal("ready", version)
      guard try await wait("ready") == version else { throw Failure("Different starting versions") }
      let won: Bool
      do {
        try await client.apply(
          .put(journal.file, previous), to: action.source, expected: digest, journal: journal)
        try journal.confirmed()
        won = true
      } catch let failure as Failure where failure.status == 412 {
        try journal.record("conflict")
        let pending = try PendingUpload(folder: journal.folder)
        guard try pending.hasVerifiedPayload(), pending.matches(client.profile) else {
          throw Failure("Missing losing edit")
        }
        won = false
      }
      let outcome = won ? "won" : "lost"
      try signal("result", outcome)
      guard try await wait("result") != outcome else {
        throw Failure("Expected exactly one successful publication")
      }
      return won ? role : 1 - role
    }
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
    let role = env["MOUNTLY_LAB_ROLE"].flatMap(Int.init)
    var winners = [String: Int]()
    for (index, step) in steps.enumerated() {
      let gate = role.map { PeerGate(root: folder, role: $0, step: index) }
      let coordinated = step.op == "duel" || step.op.hasPrefix("race-")
      if let gate, gate.role != step.client, !coordinated {
        _ = try await gate.wait("done")
        continue
      }
      let actor = peers[coordinated ? (role ?? step.client) : step.client]
      let file = files[step.client]
      let name = step.source
      let note =
        "step=\(index) op=\(step.op) client=\(step.client) source=\(name) dest=\(step.target)"
      print(note)
      do {
        actor.refresh()
        let previous = try await actor.list("").first { $0.name == name }
        if let gate, step.op.hasPrefix("race-") {
          try await gate.collide(actor, previous: #require(previous), action: step)
          continue
        }
        if let gate, step.op == "duel" {
          winners[String(index)] = try await gate.duel(actor, previous: previous, action: step)
          continue
        }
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
        try gate?.signal("done")
      } catch {
        try? Data(note.utf8).write(to: folder.appendingPathComponent("failed"))
        Issue.record(error, "\(note)")
        return
      }
    }
    let name = role == 1 ? "winners-peer.json" : "winners.json"
    try JSONEncoder().encode(winners).write(to: folder.appendingPathComponent(name))
  }
#endif
