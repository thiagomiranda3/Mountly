import CryptoKit
import Foundation
import Testing

@testable import MountCore

private func arrival(_ inbox: PromiseInbox, _ name: String, _ bytes: Data, index: Int = 0) throws
  -> URL
{
  let file = inbox.folder.appending(path: name, directoryHint: .notDirectory)
  try bytes.write(to: file, options: .withoutOverwriting)
  try inbox.received(file, index: index)
  return file
}

private func waitForAttachmentCleanup() async {
  await withCheckedContinuation { signal in
    PromiseInbox.retirements.async { signal.resume() }
  }
}

private func localDelivery(_ names: [String]) async throws -> LocalTransferSelection {
  let inbox = try PromiseInbox(count: names.count)
  var info = stat()
  try #require(lstat(inbox.folder.path, &info) == 0)
  #expect(info.st_mode & 0o777 == 0o700)
  let count = names.count
  try await withThrowingTaskGroup(of: Void.self) { group in
    for (index, name) in names.enumerated().reversed() {
      group.addTask {
        _ = try arrival(inbox, name, Data(repeating: UInt8(index), count: index * 23), index: index)
      }
    }
    try await group.waitForAll()
  }
  let files = try await inbox.finish(names: names)
  #expect(files.urls.map(\.lastPathComponent) == names)
  await #expect(throws: Failure.self) { try await inbox.finish(names: names) }
  let parent = try await LocalCopyFolder.inspect(inbox.folder)
  await #expect(throws: Failure.self) {
    try await LocalTransferSelection.capture(
      Array(files.urls.dropFirst()), in: parent, promises: files)
  }
  let plan = try await LocalTransferSelection.capture(files.urls, in: parent, promises: files)
  #expect(plan.count == count)
  return plan
}

private func reviewLocalDelivery() async throws -> URL {
  let names = ["vazio.txt", "São Paulo + 30% #1.txt", "📝.rtf"] + (3..<24).map { "Plan \($0).bin" }
  let plan = try await localDelivery(names)
  await waitForAttachmentCleanup()
  let folder = plan.folder
  try plan.checkAfterListing()
  #expect(try Set(plan.current(in: folder).map(\.name)) == Set(names))
  for (i, name) in names.enumerated() {
    let bytes = try Data(contentsOf: folder.appending(path: name))
    #expect(bytes == Data(repeating: UInt8(i), count: i * 23))
  }
  return folder
}

@Test func promisedDropRetainsTheWholeSelectionAndOrderUntilReviewEnds() async throws {
  let folder = try await reviewLocalDelivery()
  await waitForAttachmentCleanup()
  #expect(!FileManager.default.fileExists(atPath: folder.path))
}

private func cloudDelivery(_ service: CloudCopySource.Service, data: Data) async throws -> (
  CloudCopySource, URL
) {
  let inbox = try PromiseInbox(count: 1)
  let file = try arrival(inbox, "Anexo 📎.txt", data)
  let selection = try await inbox.finish(names: [file.lastPathComponent])
  return (try await CloudCopySource.select(file, for: service, promises: selection), file)
}

private func verifyCloudDelivery(_ service: CloudCopySource.Service) async throws -> URL {
  let bytes = Data("Arquivo entregue sob demanda".utf8)
  let (selection, file) = try await cloudDelivery(service, data: bytes)
  await waitForAttachmentCleanup()
  try selection.check()
  let copy = try selection.snapshot()
  #expect(copy.size == bytes.count)
  #expect(copy.digest == Data(SHA256.hash(data: bytes)))
  #expect(try Data(contentsOf: file) == bytes)
  return file.deletingLastPathComponent()
}

@Test func promisedDropSurvivesCloudReviewAndReleasesAfterSnapshot() async throws {
  for service in [CloudCopySource.Service.dropbox, .googleDrive, .oneDrive] {
    let folder = try await verifyCloudDelivery(service)
    await waitForAttachmentCleanup()
    #expect(!FileManager.default.fileExists(atPath: folder.path))
  }
}

@Test func promisedDropRejectsInvalidOrIncompleteBatches() async throws {
  #expect(throws: Failure.self) { try PromiseInbox(count: 0) }
  #expect(throws: Failure.self) { try PromiseInbox(count: LocalTransferSelection.limit + 1) }
  let inbox = try PromiseInbox(count: 2)
  _ = try arrival(inbox, "first", Data())
  #expect(throws: Failure.self) { try inbox.received(nil, index: 1) }
  #expect(throws: Failure.self) { try arrival(inbox, "late", Data(), index: 1) }
  await #expect(throws: Failure.self) { try await inbox.finish(names: ["first", "late"]) }
  for names in [[], ["other"], ["first", "other"], ["../first"]] {
    let one = try PromiseInbox(count: 1)
    _ = try arrival(one, "first", Data())
    await #expect(throws: Failure.self) { try await one.finish(names: names) }
  }
  let duplicate = try PromiseInbox(count: 2)
  let file = try arrival(duplicate, "first", Data())
  #expect(throws: Failure.self) { try duplicate.received(file, index: 1) }
  await #expect(throws: Failure.self) { try await duplicate.finish(names: ["first", "first"]) }
  let partial = try PromiseInbox(count: 2)
  _ = try arrival(partial, "first", Data())
  await #expect(throws: Failure.self) { try await partial.finish(names: ["first", "missing"]) }
}

@Test func promisedDropRejectsUnexpectedEntriesAndIndirectPaths() async throws {
  let fm = FileManager.default
  let outside = fm.temporaryDirectory.appending(path: UUID().uuidString)
  let bytes = Data("original".utf8)
  try bytes.write(to: outside, options: .withoutOverwriting)
  defer { try? fm.removeItem(at: outside) }
  for kind in ["outside", "symlink", "hardlink", "directory", "neighbor"] {
    let inbox = try PromiseInbox(count: 1)
    let file = inbox.folder.appending(path: "report")
    defer { try? fm.removeItem(at: inbox.folder) }
    switch kind {
    case "outside":
      #expect(throws: Failure.self) { try inbox.received(outside, index: 0) }
    case "symlink": try fm.createSymbolicLink(at: file, withDestinationURL: outside)
    case "hardlink": try fm.linkItem(at: outside, to: file)
    case "directory": try fm.createDirectory(at: file, withIntermediateDirectories: false)
    default:
      _ = try arrival(inbox, "report", bytes)
      try bytes.write(to: inbox.folder.appending(path: "extra"))
    }
    if kind != "neighbor" && kind != "outside" {
      #expect(throws: Failure.self) { try inbox.received(file, index: 0) }
    }
    await #expect(throws: Failure.self) { try await inbox.finish(names: ["report"]) }
  }
  #expect(try Data(contentsOf: outside) == bytes)
}

private func mutateDelivery(replace: Bool) async throws -> URL {
  let original = Data("open".utf8)
  let (cloud, file) = try await cloudDelivery(.dropbox, data: original)
  var initial = stat()
  try #require(lstat(file.path, &initial) == 0)
  let bytes = Data("edit".utf8)
  try bytes.write(to: file, options: replace ? [.atomic] : [])
  let fd = open(file.path, O_WRONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
  try #require(fd >= 0)
  defer { close(fd) }
  try #require(futimens(fd, [initial.st_atimespec, initial.st_mtimespec]) == 0)
  var changed = stat()
  try #require(fstat(fd, &changed) == 0)
  try #require(EditSession.Stamp(initial) == EditSession.Stamp(changed))
  #expect((initial.st_ino != changed.st_ino) == replace)
  #expect(throws: Failure.self) { try cloud.check() }
  #expect(throws: Failure.self) { try cloud.confirmSelection() }
  #expect(throws: Failure.self) { try cloud.snapshot() }
  return file
}

@Test func promisedDropRejectsMutationAndPreservesReplacementDuringCleanup() async throws {
  for replace in [true, false] {
    let file = try await mutateDelivery(replace: replace)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    await waitForAttachmentCleanup()
    #expect(try Data(contentsOf: file) == Data("edit".utf8))
  }
}

private func interruptedDelivery() async throws -> URL {
  let inbox = try PromiseInbox(count: 1)
  _ = try arrival(inbox, "selected", Data([42]))
  let cancelled = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try await inbox.finish(names: ["selected"])
  }
  await #expect(throws: CancellationError.self) { try await cancelled.value }
  let other = inbox.folder.appending(path: "unclaimed")
  try Data([7]).write(to: other, options: .withoutOverwriting)
  return other
}

@Test func promisedDropCancellationLeavesUnclaimedFilesAlone() async throws {
  let other = try await interruptedDelivery()
  let parent = other.deletingLastPathComponent()
  defer { try? FileManager.default.removeItem(at: parent) }
  await waitForAttachmentCleanup()
  #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["unclaimed"])
  #expect(try Data(contentsOf: other) == Data([7]))
}

@Test func promisedDropRechecksAfterPreviewAndInvalidatesLateCallbacks() async throws {
  let inbox = try PromiseInbox(count: 1)
  let name = "aprovado.txt"
  let file = try arrival(inbox, name, Data([65]))
  let batch = try await inbox.finish(names: [name])
  let plan = try await LocalTransferSelection.capture(
    [file], in: LocalCopyFolder.inspect(inbox.folder), promises: batch)
  let cloud = try await CloudCopySource.select(file, for: .googleDrive, promises: batch)
  try cloud.check()
  try plan.checkAfterListing()
  #expect(throws: Failure.self) { try arrival(inbox, "extra.txt", Data([66])) }
  #expect(throws: Failure.self) { try cloud.check() }
  #expect(throws: Failure.self) { try cloud.snapshot() }
  #expect(throws: Failure.self) { try plan.checkAfterListing() }
  #expect(throws: Failure.self) { try plan.current(in: inbox.folder) }
}

private func replaceDeliveryDirectory() async throws -> (URL, URL) {
  let inbox = try PromiseInbox(count: 1)
  let url = try arrival(inbox, "edit", Data([12]))
  let batch = try await inbox.finish(names: [url.lastPathComponent])
  let fm = FileManager.default
  let moved = inbox.folder.deletingLastPathComponent().appending(path: UUID().uuidString)
  try fm.moveItem(at: inbox.folder, to: moved)
  try fm.createDirectory(at: inbox.folder, withIntermediateDirectories: false)
  try Data([13]).write(to: url, options: .withoutOverwriting)
  #expect(throws: Failure.self) { try batch.validate([url]) }
  await #expect(throws: Failure.self) {
    try await CloudCopySource.select(url, for: .oneDrive, promises: batch)
  }
  return (inbox.folder, moved)
}

@Test func promisedDropDoesNotAdoptOrRemoveAReplacedFolder() async throws {
  let (new, moved) = try await replaceDeliveryDirectory()
  defer {
    try? FileManager.default.removeItem(at: new)
    try? FileManager.default.removeItem(at: moved)
  }
  await waitForAttachmentCleanup()
  #expect(try Data(contentsOf: new.appending(path: "edit")) == Data([13]))
  #expect(try Data(contentsOf: moved.appending(path: "edit")) == Data([12]))
}

/// Run inside the disposable MinIO selection fixture. Keep only the plan
/// across approval so a released drop view cannot remove the attachments.
private func attachmentPlan(_ storage: Storage) async throws -> TransferPreview {
  let names = ["Only me.txt", "Anexo 1.txt", "Captura 🎨.txt", "vazio.txt"]
  let body = ["do not overwrite", "attachment", "color", ""]
  let inbox = try PromiseInbox(count: names.count)
  for (index, name) in names.enumerated().reversed() {
    _ = try arrival(inbox, name, Data(body[index].utf8), index: index)
  }
  let delivery = try await inbox.finish(names: names)
  let selection = try await LocalTransferSelection.capture(
    delivery.urls, in: LocalCopyFolder.inspect(inbox.folder), promises: delivery)
  return try await TransferPreview.load(
    from: .local(selection.folder), to: .remote(storage, ""), selection: selection)
}

func checkPromisedS3Selection(_ storage: Storage, records: URL) async throws {
  let profile = storage.profile
  let puts = storage.transportHealth.operations["PUT", default: 0]
  let plan = try await attachmentPlan(storage)
  await waitForAttachmentCleanup()
  #expect(plan.sourceLabel == L("Anexos recebidos neste Mac"))
  try #require(plan.conflicts == 1 && plan.creations == 3)
  let attempt = try await plan.selectS3Additions().prepare()
  let control = DownloadControl()
  let cancelled = records.appending(path: "Cancelled")
  await #expect(throws: CancellationError.self) {
    try await attempt.send(control: control, recordingAt: cancelled) { done, _ in
      if done == 0 { control.cancel() }
    }
  }
  let batches = try await S3BatchRecord.history(profile.id, base: cancelled).records
  let folder = try #require(batches.first?.id)
  let pending = try await S3BatchRecord.load(folder, profile: profile, base: cancelled)
  #expect(pending.confirmed == 0 && pending.count == 3)
  #expect(pending.source == plan.sourceLabel)
  #expect(storage.transportHealth.operations["PUT", default: 0] == puts)
  await #expect(throws: Failure.self) {
    try await attempt.send(control: DownloadControl(), recordingAt: records)
  }
  let reviewed = try await plan.selectS3Additions().prepare()
  try await reviewed.send(control: DownloadControl(), recordingAt: records)
  try #require(storage.transportHealth.operations["PUT", default: 0] > puts)
  try plan.selection?.checkAfterListing()
  print("PASS S3 attachments, one conflict, cancel before PUT, fresh approval and three uploads")
}

#if DEBUG
  /// Hold the same file queue used by pending exports. Waiting for our
  /// own cleanup must never insert a barrier into that shared queue.
  @Test func promisedDropCleanupIsIndependentOfPendingExports() async throws {
    let gate = StalledIO()
    defer { gate.release() }
    let (events, start) = AsyncStream<Void>.makeStream()
    let export = Task {
      defer { start.finish() }
      return try await RecoveryIO.readCopy(on: RecoveryIO.files) {
        start.yield()
        return gate.hold()
      }
    }
    var entered = events.makeAsyncIterator()
    try #require(await entered.next() != nil)
    func closedInbox() throws -> URL {
      let inbox = try PromiseInbox(count: 1)
      _ = try arrival(inbox, "closed.txt", Data([1]))
      return inbox.folder
    }
    let directory = try closedInbox()
    gate.request()
    await waitForAttachmentCleanup()
    let removed = !FileManager.default.fileExists(atPath: directory.path)
    gate.release()
    #expect(try await export.value)
    #expect(removed)
  }
#endif

@Test func promisedDropAcceptsDarwinTemporaryPathSpellingAndRejectsOtherLinks() async throws {
  let inbox = try PromiseInbox(count: 2)
  let first = "São Paulo.txt"
  let second = "Planos 📎.txt"
  let name = first.decomposedStringWithCanonicalMapping
  let local = inbox.folder.appending(path: name)
  let body = Data("accent".utf8)
  try body.write(to: local, options: .withoutOverwriting)
  // The file promise callback on macOS 27 used the shorter /var spelling.
  // On a custom temp volume the system may use the same spelling throughout.
  let short = URL(filePath: MountTable.comparable(local.path), directoryHint: .notDirectory)
  try inbox.received(short, index: 0)
  _ = try arrival(inbox, second, Data([1]), index: 1)
  let selection = try await inbox.finish(names: [first, second])
  #expect(selection.urls[0].path.utf8.elementsEqual(local.path.utf8))
  let folder = try await LocalCopyFolder.inspect(inbox.folder)
  let plan = try await LocalTransferSelection.capture(
    selection.urls, in: folder, promises: selection)
  #expect(plan.count == 2 && plan.receivedAttachments)
  try plan.checkAfterListing()
  #expect(try Data(contentsOf: selection.urls[0]) == body)

  let fm = FileManager.default
  let other = try PromiseInbox(count: 1)
  let alias = other.folder.deletingLastPathComponent().appending(path: UUID().uuidString)
  let file = other.folder.appending(path: "child.txt")
  try body.write(to: file, options: .withoutOverwriting)
  defer { try? fm.removeItem(at: file) }
  try fm.createSymbolicLink(at: alias, withDestinationURL: other.folder)
  defer { try? fm.removeItem(at: alias) }
  #expect(throws: Failure.self) { try other.received(alias.appending(path: "child.txt"), index: 0) }
  await #expect(throws: Failure.self) { try await other.finish(names: ["child.txt"]) }
  #expect(try Data(contentsOf: file) == body)
}
