import Foundation
import Testing

@testable import MountCore

private func withDemoDestination(
  _ operation: (Storage, URL, URL) async throws -> Void
) async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let destination = root.appendingPathComponent("destination", isDirectory: true)
  let other = root.appendingPathComponent("other", isDirectory: true)
  defer { try? fm.removeItem(at: root) }
  for url in [destination, other] {
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
  }
  var p = Profile()
  p.name = "review"
  p.kind = .demo
  try await operation(Storage(Account(p)), destination, other)
}

private func reviewedDemo(_ storage: Storage, _ target: URL, matching: String = ".pdf") async throws
  -> ReviewedAdditions
{
  let plan = try await TransferPreview.load(from: .remote(storage, ""), to: .local(target))
  let indices = try await plan.matching(action: .create, query: matching)
  let selection = try await plan.selectAdditions(indices)
  try #require(selection.bytes <= Int64(Demo.hello.count + Demo.pdf.count))
  return try await selection.prepare()
}

@Test func copyQueueBindsTheDestinationBeforeStartingOrAddingAnItem() async throws {
  try await withDemoDestination { storage, target, other in
    let review = try await reviewedDemo(storage, target)
    let selection = review.selection
    let ticket = try await review.queued()
    let original = try await LocalCopyFolder.inspect(target)
    try selection.checkDestination(original)
    try ticket.checkDestination(original, using: storage)
    let initial = await storage.statistics()
    let foreign = try await LocalCopyFolder.inspect(other)
    #expect(throws: Failure.self) { try selection.checkDestination(foreign) }
    #expect(throws: Failure.self) { try ticket.checkDestination(foreign, using: storage) }
    let fm = FileManager.default
    let kept = other.appendingPathComponent("original", isDirectory: true)
    try fm.moveItem(at: target, to: kept)
    try fm.createDirectory(at: target, withIntermediateDirectories: false)
    let changed = try await LocalCopyFolder.inspect(target)
    #expect(throws: Failure.self) { try selection.checkDestination(changed) }
    #expect(throws: Failure.self) { try ticket.checkDestination(changed, using: storage) }
    #expect(await storage.statistics().requests == initial.requests)
    storage.resetSession()
    #expect(throws: Failure.self) { try selection.checkDestination(original) }
    #expect(throws: Failure.self) { try ticket.checkDestination(original, using: storage) }
    #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: kept.path).isEmpty)
  }
}

@Test func previewDownloadsFilteredNewFilesOnly() async throws {
  try await withDemoDestination { storage, target, _ in
    let fm = FileManager.default
    let existing = target.appendingPathComponent("Leia-me.txt")
    try Data("mine".utf8).write(to: existing)
    let review = try await reviewedDemo(storage, target)
    let selection = review.selection
    #expect(selection.bytes == Demo.pdf.count && selection.weakBytes == 0)
    #expect(selection.files == 1 && selection.folders == 1)
    #expect(selection.paths(0..<10) == ["Exemplos", "Exemplos/Montanha.pdf"])
    #expect(selection.paths(12..<13).isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: target.path) == ["Leia-me.txt"])
    #expect(await storage.statistics().bytes == 0)
    try await review.copy(control: DownloadControl())
    #expect(try Data(contentsOf: existing) == Data("mine".utf8))
    let folder = target.appendingPathComponent("Exemplos")
    #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["Montanha.pdf"])
    #expect(try Data(contentsOf: folder.appendingPathComponent("Montanha.pdf")) == Demo.pdf)
    #expect(try Set(fm.contentsOfDirectory(atPath: target.path)) == ["Exemplos", "Leia-me.txt"])
    await #expect(throws: Failure.self) { try await review.copy(control: DownloadControl()) }
    let current = try await TransferPreview.load(from: .remote(storage, ""), to: .local(target))
    await #expect(throws: Failure.self) { try await current.selectAdditions([]) }
    let other = try await current.matching(action: .unchecked, query: "")
    await #expect(throws: Failure.self) { try await current.selectAdditions(other) }
    let reverse = try await TransferPreview.load(from: .local(target), to: .remote(storage, ""))
    #expect(!reverse.offersDownload)
    await #expect(throws: Failure.self) { try await reverse.selectAdditions() }
  }
}

@Test(arguments: ["cancel", "session", "older", "late", "folder", "replaced", "ancestor", "link"])
func previewProtectsConcurrentChanges(_ event: String) async throws {
  try await withDemoDestination { storage, target, other in
    let fm = FileManager.default
    let sub = target.appendingPathComponent("Exemplos")
    let file = sub.appendingPathComponent("Montanha.pdf")
    if event != "folder" { try fm.createDirectory(at: sub, withIntermediateDirectories: false) }
    let review = try await reviewedDemo(storage, target)
    let control = DownloadControl()
    let mine = Data("changed here".utf8)
    if event == "older" { try mine.write(to: file) }
    do {
      try await review.copy(control: control) { done, _ in
        guard done == 0 else { return }
        let fm = FileManager.default
        do {
          switch event {
          case "cancel": control.cancel()
          case "session": storage.resetSession()
          case "late": try mine.write(to: file)
          case "folder": try mine.write(to: sub)
          case "replaced", "link":
            try fm.moveItem(at: sub, to: other.appendingPathComponent("original"))
            if event == "replaced" {
              try fm.createDirectory(at: sub, withIntermediateDirectories: false)
            } else {
              try fm.createSymbolicLink(at: sub, withDestinationURL: other)
            }
          case "ancestor":
            try fm.moveItem(at: target, to: other.appendingPathComponent("original"))
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
          default: Issue.record("Changed during preflight")
          }
        } catch { Issue.record(error) }
      }
      Issue.record("Published after \(event)")
    } catch is CancellationError {
      #expect(event == "cancel")
    } catch let failure as Failure {
      #expect(failure.status == 412 || event == "session")
    }
    if event == "late" || event == "older" {
      #expect(try Data(contentsOf: file) == mine)
    } else if event == "folder" {
      #expect(try Data(contentsOf: sub) == mine)
    } else {
      #expect(!fm.fileExists(atPath: file.path))
    }
    #expect(try fm.contentsOfDirectory(atPath: target.path) == ["Exemplos"])
    #expect(!fm.fileExists(atPath: other.appendingPathComponent("Montanha.pdf").path))
  }
}

#if DEBUG
  @Test func previewDoesNotUndoEarlierPublicationsAfterLateCollision() async throws {
    try await withDemoDestination { storage, target, _ in
      let fm = FileManager.default
      let child = target.appendingPathComponent("Exemplos")
      try fm.createDirectory(at: child, withIntermediateDirectories: false)
      let late = child.appendingPathComponent("Montanha.pdf")
      let plan = try await TransferPreview.load(from: .remote(storage, ""), to: .local(target))
      let indices = plan.items.indices.filter {
        plan.items[$0].id.hasSuffix("txt") || plan.items[$0].id.hasSuffix("pdf")
      }
      let selection = try await plan.selectAdditions(indices)
      try #require(selection.files == 2 && selection.folders == 0)
      let review = try await selection.prepare()
      let control = DownloadControl()
      let racing = Data("later".utf8)
      control.observeFolderVerification { _ in
        do { try racing.write(to: late, options: .withoutOverwriting) } catch {
          Issue.record(error)
        }
      }
      await #expect(throws: Failure.self) { try await review.copy(control: control) }
      #expect(try Data(contentsOf: target.appendingPathComponent("Leia-me.txt")) == Demo.hello)
      #expect(try Data(contentsOf: late) == racing)
      #expect(try Set(fm.contentsOfDirectory(atPath: target.path)) == ["Exemplos", "Leia-me.txt"])
    }
  }

  @Test(arguments: [
    "competitor", "interrupted", "staged", "hardLink", "resume", "resumeChanged", "directory",
  ])
  func previewFinalPublicationBarrier(_ event: String) async throws {
    try await withDemoDestination { storage, target, other in
      let fm = FileManager.default
      let sub = target.appendingPathComponent("Exemplos")
      try fm.createDirectory(at: sub, withIntermediateDirectories: false)
      let file = sub.appendingPathComponent("Montanha.pdf")
      let mine = Data(repeating: 9, count: Demo.pdf.count)
      let review = try await reviewedDemo(storage, target)
      let control = DownloadControl()
      control.observeFolderVerification { control in
        let fm = FileManager.default
        do {
          switch event {
          case "competitor": try mine.write(to: file)
          case "interrupted": control.cancel()
          case "staged", "hardLink":
            let privateDir = try #require(
              fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasSuffix(".partial") })
            let staged = try #require(
              fm.contentsOfDirectory(at: privateDir, includingPropertiesForKeys: nil).first)
            if event == "staged" {
              try mine.write(to: staged)
            } else {
              try fm.linkItem(at: staged, to: other.appendingPathComponent("link"))
            }
          case "directory":
            try fm.moveItem(at: sub, to: other.appendingPathComponent("saved"))
            try fm.createSymbolicLink(at: sub, withDestinationURL: other)
          default:
            control.pause()
            if event == "resumeChanged" { try mine.write(to: file) }
            control.resume()
          }
        } catch { Issue.record(error) }
      }
      if event == "resume" {
        try await review.copy(control: control)
        #expect(try Data(contentsOf: file) == Demo.pdf)
      } else {
        await #expect(throws: (any Error).self) { try await review.copy(control: control) }
        if event == "competitor" || event == "resumeChanged" {
          #expect(try Data(contentsOf: file) == mine)
        } else {
          #expect(!fm.fileExists(atPath: file.path))
        }
      }
      if event == "staged" || event == "hardLink" {
        let privateDir = try #require(
          fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasSuffix(".partial") })
        let staged = try #require(
          fm.contentsOfDirectory(at: privateDir, includingPropertiesForKeys: nil).first)
        #expect(try Data(contentsOf: staged) == (event == "staged" ? mine : Demo.pdf))
      } else {
        #expect(try fm.contentsOfDirectory(atPath: target.path) == ["Exemplos"])
      }
    }
  }
#endif
