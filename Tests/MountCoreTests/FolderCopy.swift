import Foundation
import Testing

@testable import MountCore

private actor PreviewProgressSample {
  private var calls = 0
  private var position: Int64 = -1
  func update(_ value: Int64, _ total: Int64) {
    #expect(value > position && value <= total && total == 80_000)
    if calls == 0 { #expect(value == 0) }
    if calls == 1 { #expect(value == 8) }
    position = value
    calls += 1
  }
  func finish() -> Int {
    #expect(position == 80_000)
    return calls
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BATCH_LAB"] != nil))
func folderRestart() async throws {
  let env = ProcessInfo.processInfo.environment
  let base = URL(filePath: try #require(env["MOUNTLY_BATCH_LAB"]), directoryHint: .isDirectory)
  let name = "Batch"
  var p = Profile()
  p.name = name
  p.kind = .dav
  p.id = try #require(UUID(uuidString: env["MOUNTLY_BATCH_ID"] ?? ""))
  p.host = "127.0.0.1"
  p.port = try #require(Int(env["MOUNTLY_BATCH_PORT"] ?? ""))
  p.allowPlain = true
  p.ttl = 300
  let storage = try Storage(Account(p))
  let dest = base.appendingPathComponent("Recovered")
  let action = env["MOUNTLY_BATCH_ACTION"]
  if let action, action.hasPrefix("recheck-") {
    try await recheckSavedDAVBatch(storage, profile: p, destination: dest, mode: action)
    return
  }
  if action == "preview" {
    let start = ContinuousClock.now
    let plan = try await TransferPreview.load(from: .remote(storage, name), to: .local(base))
    let elapsed = start.duration(to: .now)
    try #require(plan.files == 10_000 && plan.folders == 0 && plan.bytes == 80_000)
    #expect(plan.items.first?.id == "00000000")
    #expect(plan.items.last?.id == "00009999")
    #expect(plan.conflicts == 0 && plan.unchecked == 0)
    try await plan.revalidate()
    #expect(await storage.statistics().bytes == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
    print("PASS preview 10000 files", elapsed)
    return
  }
  if ["changed-tag", "cut-wire", "weak-copy", "weak-final", "new-items"].contains(action) {
    let plan = try await TransferPreview.load(from: .remote(storage, name), to: .local(base))
    let selected = try await plan.selectAdditions()
    let reviewed = try await selected.prepare()
    let queued = try await reviewed.queued()
    if action == "new-items" {
      #expect(queued.payloadSize == 32)
      print("PASS queued manifest bytes", queued.payloadSize)
      let start = ContinuousClock.now
      let updates = PreviewProgressSample()
      let initial = try ProcessSample()
      try await queued.copy(
        using: storage, control: DownloadControl(),
        progress: { done, total in
          await updates.update(done, total)
        })
      let elapsed = start.duration(to: .now)
      let final = try ProcessSample()
      let calls = await updates.finish()
      #expect(calls >= 3 && calls <= 3 + Int(elapsed / Duration.milliseconds(150)))
      print(
        "PASS reviewed 10000 files", elapsed, "updates", calls, "CPU us", final.cpu - initial.cpu,
        "RSS delta", final.peak - initial.peak)
    } else {
      try #require(plan.files == 16)
      #expect(selected.weakBytes == (action?.hasPrefix("weak") == true ? 128 : 0))
      await #expect(throws: Failure.self) {
        try await queued.copy(using: storage, control: DownloadControl())
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
    }
    return
  }
  let folder = try await LocalCopyFolder.inspect(base)
  let review = try await CopyApproval(
    dest, in: folder, from: storage, generation: storage.sessionGeneration
  ).reviewCheckpoint(for: name, isFolder: true)
  #expect(await storage.statistics().requests == 0)
  let approval: CopyApproval?
  switch review {
  case .fresh(let checked):
    try #require(action == "stop")
    approval = checked
  case .batch(let checked, let records, let incomplete):
    try #require(action != "stop")
    if action == "resume" {
      try #require(records == 7999 && incomplete)
      print("PASS 7999 complete records, incomplete last receipt, no network")
    }
    approval = checked
  default:
    try #require(action == "reject")
    approval = nil
  }
  if action == "reject" {
    await #expect(throws: Failure.self) {
      try await storage.downloadFolder(
        name, to: dest, control: DownloadControl(), approval: approval
      ) { _, _ in }
    }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
    return
  }
  try await storage.downloadFolder(
    name, to: dest, control: DownloadControl(), approval: approval
  ) { done, _ in
    if action == "stop", done == 8000 * 8 {
      print("INTERRUPT after 8000")
      fflush(nil)
      Darwin._exit(71)
    }
  }
  #expect(action == "resume")
}

private func recheckSavedDAVBatch(
  _ storage: Storage, profile: Profile, destination: URL, mode: String
) async throws {
  let fm = FileManager.default
  let selected: [String: Bool]? =
    mode.hasSuffix("-picked") ? ["00000000": false, "00000001": false, "00000002": false] : nil
  let control = DownloadControl()
  if mode == "recheck-final" {
    #if DEBUG
      control.observeFolderVerification { current in
        current.pause()
        current.resume()
      }
    #else
      throw Failure("The final verification probe requires a debug build.")
    #endif
  }
  let afterFirstTwo = mode == "recheck-paused" || mode == "recheck-stable"
  let resume = mode == "recheck-resume" || selected != nil
  let staged = FolderCopy.staging(destination).appendingPathComponent("contents")
  if resume {
    let interrupted = DownloadControl()
    await #expect(throws: CancellationError.self) {
      try await storage.downloadFolder(
        "Batch", to: destination, control: interrupted, selection: selected
      ) { done, _ in
        if done == 16 { interrupted.cancel() }
      }
    }
    try #require(!fm.fileExists(atPath: destination.path))
    try #require(try fm.contentsOfDirectory(atPath: staged.path).count == 2)
  }
  let source = resume ? try Storage(Account(profile)) : storage
  @Sendable func copy() async throws {
    try await source.downloadFolder(
      "Batch", to: destination, control: control, selection: selected
    ) { done, _ in
      if afterFirstTwo && done == 16 {
        control.pause()
        control.resume()
      }
    }
  }
  let expected: URL
  if mode == "recheck-stable" {
    try await copy()
    expected = destination
  } else {
    await #expect(throws: Failure.self) { try await copy() }
    try #require(!fm.fileExists(atPath: destination.path))
    expected = staged
  }
  let item = expected.appendingPathComponent("00000001")
  #expect(try Data(contentsOf: item) == Data("00000001".utf8))
}

func verifyFolderCopy(_ account: Account) async throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let dest = dir.appendingPathComponent("download")
  let client = try Storage(account)
  let selectedFolder = try await LocalCopyFolder.inspect(dir)
  let consent = CopyApproval(
    dest, in: selectedFolder, from: client, generation: client.sessionGeneration)
  let control = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await client.downloadFolder("Batch", to: dest, control: control, approval: consent) {
      done, total in
      if done > 0 && done < total { control.cancel() }
    }
  }
  let staged = FolderCopy.staging(dest).appendingPathComponent("contents/file")
  #expect(!fm.fileExists(atPath: dest.path))
  #expect(try Data(contentsOf: staged) == Data("first".utf8))
  var other = account
  other.profile.id = UUID()
  if other.profile.kind.usesFTP { other.profile.exclusiveFTPWriter = true }
  let foreign = try Storage(other)
  await #expect(throws: Failure.self) {
    try await foreign.downloadFolder("Batch", to: dest, control: DownloadControl()) { _, _ in }
  }
  #expect(await foreign.statistics().bytes == 0)
  let resumed = try Storage(account)
  let again = CopyApproval(
    dest, in: selectedFolder, from: resumed, generation: resumed.sessionGeneration)
  try await resumed.downloadFolder("Batch", to: dest, control: DownloadControl(), approval: again) {
    _, _ in
  }
  #expect(try Data(contentsOf: dest.appendingPathComponent("file")) == Data("first".utf8))
  #expect(try Data(contentsOf: dest.appendingPathComponent("zero")).isEmpty)
  #expect(try Data(contentsOf: dest.appendingPathComponent("nested/café")) == Data("second".utf8))
  #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["download"])

  try await verifyComparison(client, folder: dest)
  let picked = dir.appendingPathComponent("selection")
  let chosen = ["nested": true, "file": false]
  let partial = DownloadControl()
  await #expect(throws: CancellationError.self) {
    try await client.downloadFolder("Batch", to: picked, control: partial, selection: chosen) {
      done, total in
      if done > 0 && done < total { partial.cancel() }
    }
  }
  #expect(!fm.fileExists(atPath: picked.path))
  for selection in [
    ["file": false, "zero": false], ["file": false, "nested": false],
    ["missing": true], ["../other": false], [:],
  ] {
    await #expect(throws: Failure.self) {
      try await client.downloadFolder(
        "Batch", to: picked, control: DownloadControl(), selection: selection
      ) { _, _ in }
    }
    #expect(!fm.fileExists(atPath: picked.path))
  }
  try await Storage(account).downloadFolder(
    "Batch", to: picked, control: DownloadControl(), selection: chosen
  ) { _, _ in }
  #expect(try Set(fm.contentsOfDirectory(atPath: picked.path)) == ["file", "nested"])
  #expect(try Data(contentsOf: picked.appendingPathComponent("file")) == Data("first".utf8))
  #expect(try Data(contentsOf: picked.appendingPathComponent("nested/café")) == Data("second".utf8))
  print(
    "PASS selected files and folders, cancellation, resume and changed set", account.profile.kind)
  let conflict = dir.appendingPathComponent("other")
  await #expect(throws: Failure.self) {
    try await client.downloadFolder("Batch", to: conflict, control: DownloadControl()) {
      done, total in
      if done == total { try? Data("other".utf8).write(to: conflict, options: .withoutOverwriting) }
    }
  }
  #expect(try Data(contentsOf: conflict) == Data("other".utf8))
  print("PASS folder resume, account mismatch and exclusive destination", account.profile.kind)

  // The replacement directory belongs to the peer. Refusing the final
  // rename of the whole tree is too late if it already received files.
  let switched = dir.appendingPathComponent("switched")
  let parent = FolderCopy.staging(switched).appendingPathComponent("contents/nested")
  let prior = dir.appendingPathComponent("prior")
  await #expect(throws: Failure.self) {
    try await client.downloadFolder("Batch", to: switched, control: DownloadControl()) { done, _ in
      guard done == 0 else { return }
      do {
        try FileManager.default.moveItem(at: parent, to: prior)
        try FileManager.default.createDirectory(
          at: parent, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
      } catch { Issue.record(error) }
    }
  }
  #expect(!fm.fileExists(atPath: switched.path))
  #expect(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
  #expect(try fm.contentsOfDirectory(atPath: prior.path).isEmpty)
  print("PASS replaced nested destination preserved", account.profile.kind)
}

@Test func batchOwnershipAndConflicts() async throws {
  let fm = FileManager.default
  let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }
  let dest = dir.appendingPathComponent("Folder")
  var plan = FolderSnapshot()
  plan.identity = Data(repeating: 1, count: 32)
  plan.directories.append("nested")
  let original = try FolderCopy(dest, plan: plan)
  #expect(throws: Failure.self) { try FolderCopy(dest, plan: plan) }
  let old = dir.appendingPathComponent("previous")
  try fm.moveItem(at: original.tree, to: old)
  try fm.createDirectory(at: original.tree, withIntermediateDirectories: false)
  await #expect(throws: Failure.self) {
    try await original.publish(dest, review: {}, ready: { true })
  }
  #expect(fm.fileExists(atPath: old.appendingPathComponent("nested").path))
  #expect(!fm.fileExists(atPath: dest.path))

  let second = dir.appendingPathComponent("Second")
  try fm.createSymbolicLink(at: FolderCopy.staging(second), withDestinationURL: old)
  #expect(throws: Failure.self) { try FolderCopy(second, plan: plan) }
  #expect(try fm.contentsOfDirectory(atPath: old.path) == ["nested"])
}

@Test func selectedRootItems() async throws {
  var p = Profile()
  p.kind = .demo
  p.name = "Demo"
  let storage = try Storage(Account(p))
  let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: dest) }
  await #expect(throws: Failure.self) {
    try await storage.downloadFolder("", to: dest, control: DownloadControl()) { _, _ in }
  }
  try await storage.downloadFolder(
    "", to: dest, control: DownloadControl(),
    selection: ["Leia-me.txt": false]
  ) { _, _ in }
  #expect(try FileManager.default.contentsOfDirectory(atPath: dest.path) == ["Leia-me.txt"])
  #expect(try Data(contentsOf: dest.appendingPathComponent("Leia-me.txt")) == Demo.hello)
}
