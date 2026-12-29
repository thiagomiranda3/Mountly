import Foundation
import Testing

@testable import MountCore

private func queueSetup(
  _ body: (Storage, URL, [URL]) async throws -> Void
) async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let folders = ["A", "B", "C", "A/Z", "AB"].map { root.appendingPathComponent($0) }
  defer { try? fm.removeItem(at: root) }
  for url in folders { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
  var p = Profile()
  p.name = "Server"
  p.kind = .demo
  try await body(Storage(Account(p)), root, folders)
}

private func queuedPDF(_ storage: Storage, _ target: URL) async throws -> QueuedAdditions {
  let plan = try await TransferPreview.load(from: .remote(storage, ""), to: .local(target))
  let indices = try await plan.matching(action: .create, query: ".pdf")
  let selection = try await plan.selectAdditions(indices)
  try #require(selection.bytes == Demo.pdf.count && selection.folders == 1 && selection.files == 1)
  return try await selection.prepare().queued()
}

@Test func copyQueueOrderAndExplicitStart() async throws {
  try await queueSetup { storage, _, folders in
    let a = try await queuedPDF(storage, folders[0])
    let b = try await queuedPDF(storage, folders[1])
    let c = try await queuedPDF(storage, folders[2])
    let child = try await queuedPDF(storage, folders[3])
    let sibling = try await queuedPDF(storage, folders[4])
    let initial = await storage.statistics()
    var queue = CopyQueue()
    func claim(_ id: UUID) -> Bool { queue.claim(id) }
    try queue.append(a)
    #expect(throws: Failure.self) { try queue.append(a) }
    #expect(throws: Failure.self) { try queue.append(child) }
    try queue.append(sibling)
    try queue.append(b)
    queue.move(a.id, earlier: true)
    queue.move(b.id, earlier: true)
    queue.move(a.id, earlier: false)
    #expect(queue.waiting.map(\.id) == [b.id, a.id, sibling.id])
    #expect(queue.bytes == 3 * Int64(Demo.pdf.count))
    #expect(!queue.running && queue.next == nil && queue.active == nil)
    #expect(!claim(a.id))
    queue.start()
    #expect(!claim(a.id))
    #expect(claim(b.id))
    #expect(!claim(a.id) && queue.active?.id == b.id)
    queue.remove(b.id)
    #expect(queue.active?.id == b.id)
    try queue.append(c)
    queue.move(c.id, earlier: true)
    #expect(queue.waiting.map(\.id) == [a.id, sibling.id, c.id])
    #expect(!queue.scheduled(c.id))
    queue.remove(sibling.id)
    queue.finish(a.id, completed: true)
    #expect(queue.active?.id == b.id)
    queue.finish(b.id, completed: true)
    #expect(queue.next?.id == a.id)
    #expect(claim(a.id))
    #expect(throws: Failure.self) { try queue.append(child) }
    queue.finish(a.id, completed: true)
    #expect(!queue.running && queue.next == nil && queue.waiting.map(\.id) == [c.id])
    try queue.append(child)
    #expect(throws: Failure.self) { try queue.append(a) }
    queue.start()
    #expect(claim(c.id))
    queue.pause()
    queue.finish(c.id, completed: true)
    #expect(queue.next == nil && queue.waiting.map(\.id) == [child.id])
    try queue.append(b)
    queue.start()
    #expect(claim(child.id))
    queue.finish(child.id, completed: false)
    #expect(!queue.running && queue.waiting.map(\.id) == [b.id])
    #expect(queue.invalidate(UUID()) == 0)
    #expect(queue.invalidate(storage.profile.id) == 1 && queue.isEmpty)
    let end = await storage.statistics()
    #expect(end.requests == initial.requests && end.bytes == initial.bytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folders[1].path).isEmpty)
  }
}

@Test(arguments: ["session", "owner", "folder", "new", "kept", "valid"])
func queuedReviewBindsTheSessionAndTarget(_ event: String) async throws {
  try await queueSetup { storage, root, folders in
    let fm = FileManager.default
    let target = folders[1]
    let kept = target.appendingPathComponent("kept")
    try Data("keep".utf8).write(to: kept)
    let pending = try await queuedPDF(storage, target)
    #expect(pending.matches(storage) && pending.payloadSize == 32 + 2 * MemoryLayout<Int>.stride)
    var using = storage
    switch event {
    case "session": storage.resetSession()
    case "owner": using = try Storage(Account(storage.profile))
    case "folder":
      try fm.moveItem(at: target, to: root.appendingPathComponent("old"))
      try fm.createDirectory(at: target, withIntermediateDirectories: false)
    case "new": try Data().write(to: target.appendingPathComponent("new"))
    case "kept": try Data("edit".utf8).write(to: kept)
    default: break
    }
    if event == "valid" {
      let restored = try await pending.restore(using: using)
      #expect(restored.selection.paths(0..<100) == ["Exemplos", "Exemplos/Montanha.pdf"])
      try await restored.copy(control: DownloadControl())
      #expect(
        try Data(contentsOf: target.appendingPathComponent("Exemplos/Montanha.pdf")) == Demo.pdf)
      #expect(try Data(contentsOf: kept) == Data("keep".utf8))
    } else {
      await #expect(throws: Failure.self) { try await pending.restore(using: using) }
      #expect(!fm.fileExists(atPath: target.appendingPathComponent("Exemplos").path))
      #expect(await using.statistics().bytes == 0)
    }
  }
}

@Test func queuedReviewReleasesStorageAndBulkListings() async throws {
  try await queueSetup { storage, _, folders in
    weak var owner: Storage?
    let job: QueuedAdditions
    do {
      let temporary = try Storage(Account(storage.profile))
      owner = temporary
      job = try await queuedPDF(temporary, folders[0])
    }
    #expect(owner == nil)
    #expect(!job.matches(storage))
    await #expect(throws: Failure.self) { try await job.restore(using: storage) }
    let full = try await TransferPreview.load(from: .remote(storage, ""), to: .local(folders[0]))
    let selected = try await full.selectAdditions()
    #expect(selected.count == 4)
    #expect(try await full.filtered(action: .preserve, query: "").includesNewItems == false)
    #expect(try await full.filtered(action: nil, query: "PDF").includesNewItems)
  }
}

@Test func copyQueueLimitsAndPriorSessionDrop() async throws {
  try await queueSetup { storage, root, _ in
    var p = Profile()
    p.kind = .demo
    p.name = "Alternate"
    let alternate = try Storage(Account(p))
    var queue = CopyQueue()
    let fm = FileManager.default
    for i in 0...32 {
      let location = root.appendingPathComponent(String(i))
      try fm.createDirectory(at: location, withIntermediateDirectories: true)
      let task = try await queuedPDF(i.isMultiple(of: 2) ? storage : alternate, location)
      if i == 32 {
        #expect(throws: Failure.self) { try queue.append(task) }
      } else {
        try queue.append(task)
      }
    }
    #expect(queue.waiting.count == 32)
    queue.start()
    let removed = queue.invalidate(storage.profile.id)
    #expect(removed == 16 && !queue.running && queue.waiting.count == 16)
    #expect(queue.waiting.allSatisfy { $0.volume == alternate.profile.id })
    queue.invalidate()
    #expect(queue.isEmpty)
    #expect(await storage.statistics().bytes == 0)
  }
}
