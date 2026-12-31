import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// Compare the literal response with the parser independently. The loopback
  /// lab serves flat, unescaped ASCII names. Retain only one bounded listing
  /// per operation, then report counts without logging the XML or object names.
  final class LabDirectoryPage: Sendable {
    private struct Page {
      let data: Data
      let entries: [Entry]?
    }

    private let listing = Mutex<[Page]?>(nil)

    func attach(_ client: Storage) async throws {
      try await client.observeDirectoryPages { [self] data, entries, first in
        capture(data, entries: entries, first: first)
      }
    }

    func capture(_ data: Data, entries: [Entry]?, first: Bool) {
      listing.withLock { pages in
        if first { pages = [] }
        guard let count = pages?.count, count < 8, data.count <= 128 << 10,
          (entries?.count ?? 0) <= 1000
        else {
          pages = nil
          return
        }
        pages?.append(Page(data: data, entries: entries))
      }
    }

    func clear() { listing.withLock { $0 = nil } }

    var counts: String { report?.counts ?? "unavailable" }

    // Only a real byte-identical duplicate on the wire can explain this
    // specific failure. Never downgrade a decoder mismatch or a generic 409.
    func explains(_ error: Failure, beforePut: Bool) -> Bool {
      guard beforePut, error.status == 409, let report, report.identical else { return false }
      var seen = Set<String>()
      for key in report.raw where !seen.insert(key).inserted {
        if error.message == Compatibility.collision(in: "", key, key).message { return true }
      }
      return false
    }

    private var report: (counts: String, raw: [String], identical: Bool)? {
      guard let pages = listing.withLock({ $0 }), !pages.isEmpty else { return nil }
      var raw = [String]()
      var parsed = [String]()
      var duplicatePages = 0
      var rejected = false
      for page in pages {
        guard let xml = String(data: page.data, encoding: .utf8),
          !xml.contains("<CommonPrefixes>"), !xml.contains("<EncodingType>url</EncodingType>")
        else { return nil }
        let fields = xml.components(separatedBy: "<Key>").dropFirst()
        let names = fields.compactMap { field -> String? in
          guard let end = field.range(of: "</Key>") else { return nil }
          let name = field[..<end.lowerBound]
          guard name.utf8.allSatisfy({ $0 < 128 }), !name.contains("&"), !name.contains("<")
          else { return nil }
          return String(name)
        }
        guard names.count == fields.count else { return nil }
        if names.count != Set(names).count { duplicatePages += 1 }
        raw += names
        if let entries = page.entries { parsed += entries.map(\.name) } else { rejected = true }
      }
      let wire =
        "pages=\(pages.count) keys=\(raw.count) distinct=\(Set(raw).count) repeatedPages=\(duplicatePages)"
      guard !rejected else { return (wire + " parsed=rejected", raw, false) }
      let counts =
        wire + " parsed=\(parsed.count) unique=\(Set(parsed).count) identical=\(raw == parsed)"
      return (counts, raw, raw == parsed)
    }
  }

  @Test func labDirectoryTraceDistinguishesParserAndPageDuplicates() {
    let trace = LabDirectoryPage()
    let raw = Data("<Key>alpha</Key><Key>beta</Key>".utf8)
    let a = Entry(name: "alpha")
    let b = Entry(name: "beta")
    let duplicate = Compatibility.collision(in: "", "alpha", "alpha")
    trace.capture(raw, entries: [a, a], first: true)
    #expect(!trace.explains(duplicate, beforePut: true))
    #expect(
      trace.counts == "pages=1 keys=2 distinct=2 repeatedPages=0 parsed=2 unique=1 identical=false")
    trace.capture(raw, entries: [a, b], first: true)
    trace.capture(raw, entries: [a, b], first: false)
    #expect(
      trace.counts == "pages=2 keys=4 distinct=2 repeatedPages=0 parsed=4 unique=2 identical=true")
    #expect(trace.explains(duplicate, beforePut: true))
    #expect(!trace.explains(duplicate, beforePut: false))
    #expect(!trace.explains(Failure("Different conflict", 409), beforePut: true))
    #expect(!trace.explains(Compatibility.collision(in: "", "other", "other"), beforePut: true))
    trace.capture(raw, entries: nil, first: true)
    #expect(trace.counts == "pages=1 keys=2 distinct=2 repeatedPages=0 parsed=rejected")
    trace.clear()
    trace.capture(raw, entries: [a, b], first: false)
    #expect(trace.counts == "unavailable")
    for index in 0...9 { trace.capture(raw, entries: [a, b], first: index == 0) }
    #expect(trace.counts == "unavailable")
    trace.capture(Data(repeating: 32, count: (128 << 10) + 1), entries: [], first: true)
    #expect(trace.counts == "unavailable")
    trace.capture(Data("<Key>escape&amp;me</Key>".utf8), entries: [], first: true)
    #expect(trace.counts == "unavailable")
  }

  private struct LabStep: Decodable, Sendable {
    let op, source, target, text: String
    let client: Int
  }

  private struct Restart: Codable {
    let index: Int
    let winners: [String: Int]
    let journal: URL
  }

  private struct PeerGate: Sendable {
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

    func pause(_ env: [String: String]) throws {
      let watch = Process()
      watch.executableURL = URL(filePath: try #require(env["MOUNTLY_LAB_PYTHON"]))
      watch.arguments = [
        try #require(env["MOUNTLY_LAB_WATCH"]), String(getpid()),
        path("stopped", role).path, path("resume", 1 - role).path,
      ]
      watch.environment = env.merging(["MOUNTLY_PEER": "A"]) { _, new in new }
      try watch.run()
      watch.waitUntilExit()
      guard watch.terminationStatus == 0 else { throw Failure("Pause not observed") }
    }

    func verifyPending(_ folder: URL, step action: LabStep, client: Storage, state: String) throws {
      let item = try PendingUpload(folder: folder)
      let exported = root.appending(path: "export-\(step)")
      guard item.state == state, item.path == action.source,
        item.matches(client.profile), try item.hasVerifiedPayload(), try item.export(to: exported),
        try Data(contentsOf: exported) == Data((action.text + String(role)).utf8)
      else { throw Failure("Missing or changed interrupted upload at \(step)") }
    }

    func interrupt(
      _ client: Storage, previous: Entry?, file: URL, action: LabStep,
      winners: [String: Int]
    ) async throws {
      let bytes = try Data(contentsOf: file)
      let journal = try Journal(
        profile: client.profile, path: action.source, size: Int64(bytes.count),
        version: previous?.etag ?? "", base: root.appending(path: "fault-\(step)"))
      let staged = try FileHandle(forWritingTo: journal.file)
      try staged.write(contentsOf: bytes)
      try staged.synchronize()
      try staged.close()
      let digest = try fileDigest(journal.file)
      try journal.beginUpload(digest)
      if action.op.hasPrefix("exit-") {
        let record = Restart(index: step, winners: winners, journal: journal.folder)
        try JSONEncoder().encode(record).write(
          to: root.appending(path: "restart-\(role).json"), options: .atomic)
        let terminate: @Sendable () -> Void = {
          do {
            try signal("exit")
            _exit(73)
          } catch { _exit(74) }
        }
        if action.op == "exit-before" { terminate() }
        try await client.observeWriteStages { if $0 == "published" { terminate() } }
        try await client.apply(
          .put(journal.file, previous), to: action.source,
          expected: digest, journal: journal)
        throw Failure("Missed deliberate exit")
      }
      let control = try JSONEncoder().encode(
        ["source": action.source, "mode": action.op, "index": String(step)])
      try control.write(to: root.appending(path: "cut.json"), options: .atomic)
      try await expectRefusal {
        try await client.apply(
          .put(journal.file, previous), to: action.source,
          expected: digest, journal: journal)
      }
      try journal.record("unconfirmed")
      try verifyPending(journal.folder, step: action, client: client, state: "unconfirmed")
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
          try await client.apply(.move(target), to: action.source, ifMatch: previous.etag, moveRoot: root.appending(path: "move-logs"))
        default: throw Failure("Unknown race")
        }
        throw Failure("A stale operation replaced the other writer")
      } catch let error as Failure where error.status == 412 {
        try signal("refused")
      }
    }

    func duel(_ client: Storage, previous: Entry?, action: LabStep, page: LabDirectoryPage)
      async throws -> Int
    {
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
      // The competing publish may change a directory during the preflight.
      // Keep the failure and the losing edit. Do not issue a second PUT.
      page.clear()
      let attempted = Mutex(false)
      try await client.interceptPublication { _ in attempted.withLock { $0 = true } }
      let won: Bool
      do {
        try await client.apply(
          .put(journal.file, previous), to: action.source, expected: digest, journal: journal)
        try journal.confirmed()
        won = true
      } catch let failure as Failure {
        if failure.status != 412 {
          let beforePut = !attempted.withLock { $0 }
          guard page.explains(failure, beforePut: beforePut) else { throw failure }
          try signal("ambiguous")
          print("REFUSED step=\(step) role=\(role) before PUT \(page.counts)")
        }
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
    let page = LabDirectoryPage()
    func client(proxy: Bool = false) async throws -> Storage {
      var p = Profile()
      p.kind = .s3
      p.host = "127.0.0.1"
      p.port = proxy ? try #require(env["MOUNTLY_LAB_PORT"].flatMap(Int.init)) : port
      if let uuid = env["MOUNTLY_LAB_ID"].flatMap(UUID.init(uuidString:)) { p.id = uuid }
      p.readOnly = false
      p.allowPlain = true
      p.user = "fixture"
      p.bucket = "mountly-version-lab"
      p.name = "Version lab"
      let storage = try Storage(Account(p, secret: "test-only"))
      try await page.attach(storage)
      return storage
    }
    var peers = try await [client(), client()]
    let files = [folder.appendingPathComponent("a"), folder.appendingPathComponent("b")]
    let role = env["MOUNTLY_LAB_ROLE"].flatMap(Int.init)
    var winners = [String: Int]()
    var start = 0
    if let role, env["MOUNTLY_LAB_FAULTS"] == "1" {
      let file = folder.appending(path: "restart-\(role).json")
      if FileManager.default.fileExists(atPath: file.path) {
        let state = try JSONDecoder().decode(Restart.self, from: Data(contentsOf: file))
        let gate = PeerGate(root: folder, role: role, step: state.index)
        let action = steps[state.index]
        guard action.op.hasPrefix("exit-"), action.client == role else {
          throw Failure("Invalid checkpoint")
        }
        // Reopen, inspect and export the bytes offline, never play the request again.
        try gate.verifyPending(state.journal, step: action, client: peers[role], state: "uploading")
        winners = state.winners
        start = state.index + 1
        try FileManager.default.removeItem(at: file)
        try gate.signal("reopened")
        try gate.signal("done")
      }
    }
    for (index, step) in steps.enumerated().dropFirst(start) {
      let gate = role.map { PeerGate(root: folder, role: $0, step: index) }
      let coordinated = step.op == "duel" || step.op.hasPrefix("race-")
      if let gate, gate.role != step.client, !coordinated {
        if step.op == "pause" {
          _ = try await gate.wait("stopped")
          peers[gate.role].refresh()
          _ = try await peers[gate.role].list("")
          try gate.signal("resume")
        }
        _ = try await gate.wait("done")
        continue
      }
      let actor = peers[coordinated ? (role ?? step.client) : step.client]
      let file = files[step.client]
      let name = step.source
      let note =
        "step=\(index) op=\(step.op) client=\(step.client) source=\(name) dest=\(step.target)"
      print(note)
      page.clear()
      do {
        actor.refresh()
        let previous = try await actor.list("").first { $0.name == name }
        if env["MOUNTLY_LAB_PREFIX"] != nil {
          print("LIST step=\(index) role=\(role ?? step.client) \(page.counts)")
        }
        if let gate, step.op.hasPrefix("race-") {
          try await gate.collide(actor, previous: #require(previous), action: step)
          continue
        }
        if let gate, step.op == "duel" {
          let fault = role == 1 && index == steps.count - 1 && env["MOUNTLY_LAB_DUPLICATE"] == "1"
          let writer = fault ? try await client(proxy: true) : actor
          winners[String(index)] = try await gate.duel(
            writer, previous: previous, action: step, page: page)
          continue
        }
        try Data((step.text + String(step.client)).utf8).write(to: file)
        switch step.op {
        case "pause", "cut-request", "lose-reply", "exit-before", "exit-after", "tiny":
          guard let gate, env["MOUNTLY_LAB_FAULTS"] == "1" else {
            throw Failure("Invalid fault plan")
          }
          switch step.op {
          case "pause":
            try gate.pause(env)
            try await actor.apply(.put(file, previous), to: name)
          case "tiny":
            let disk = URL(filePath: try #require(env["MOUNTLY_LAB_VOLUME"]))
            let target = disk.appending(path: "attempt-\(index)")
            do {
              _ = try Journal(
                profile: actor.profile, path: name, size: 1024, version: "", base: target)
              throw Failure("Low storage accepted")
            } catch let failure as Failure where failure.status == 507 {}
            let entries = try FileManager.default.contentsOfDirectory(
              atPath: target.appending(path: actor.profile.id.uuidString).path)
            guard entries.isEmpty else { throw Failure("Left a partial journal") }
          default:
            let writer = try await step.op.hasPrefix("exit-") ? actor : client(proxy: true)
            try await gate.interrupt(
              writer, previous: previous, file: file, action: step, winners: winners)
          }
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
        case "move": try await actor.apply(.move(step.target), to: name, moveRoot: folder.appending(path: "move-logs"))
        case "copy": try await actor.apply(.copyS3(step.target, try #require(previous)), to: name)
        case "delete":
          try await actor.apply(.delete, to: name, ifMatch: try #require(previous).etag)
        case "stale":
          try await expectRefusal { try await actor.apply(.delete, to: name, ifMatch: "\"stale\"") }
        case "reopen":
          actor.resetSession()
          peers[step.client] = try await client()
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
        Issue.record(error, "\(note) last directory page \(page.counts)")
        return
      }
    }
    let name = role == 1 ? "winners-peer.json" : "winners.json"
    try JSONEncoder().encode(winners).write(to: folder.appendingPathComponent(name))
  }
#endif
