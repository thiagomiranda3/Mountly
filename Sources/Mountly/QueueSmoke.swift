#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor func exerciseCopyQueue(_ model: Manager, source: Storage, under root: URL) async throws
  {
    let fm = FileManager.default
    let volume = source.profile.id
    func task(_ name: String) async throws -> QueuedAdditions {
      let target = root.appendingPathComponent(name)
      try fm.createDirectory(at: target, withIntermediateDirectories: true)
      let plan = try await TransferPreview.load(from: .remote(source, ""), to: .local(target))
      let indices = try await plan.matching(action: .create, query: "Leia-me.txt")
      let selected = try await plan.selectAdditions(indices)
      guard selected.count == 1, selected.bytes < 4096 else {
        throw Failure("Unexpected selection")
      }
      return try await selected.prepare().queued()
    }
    func path(_ task: QueuedAdditions) -> URL { task.target.appendingPathComponent("Leia-me.txt") }
    func present(_ task: QueuedAdditions) -> Bool { fm.fileExists(atPath: path(task).path) }
    func settle() async throws {
      for _ in 0..<200 where model.busy {
        try await Task.sleep(for: .milliseconds(25))
      }
      guard !model.busy, model.copyQueue.active == nil else { throw Failure("Copy queue blocked") }
    }

    let a = try await task("Studio")
    let b = try await task("Fotos de viagem 2026")
    let c = try await task("Documentos do projeto e anexos do cliente")
    let d = try await task("Archive")
    for item in [a, b, c] { try model.enqueue(item) }
    try capture(Panel(model: model, closePanel: {}), "queue-indicator")
    try capture(CopyQueueSection(model: model).frame(width: 336).padding(12), "copy-queue")
    try model.enqueue(d)
    try capture(CopyQueueSection(model: model).frame(width: 336).padding(12), "queue-pages")
    model.copyQueue.remove(d.id)
    try capture(
      CopyQueueSection(model: model, query: "fotos").frame(width: 336).padding(12), "queue-filter")
    model.copyQueue.move(b.id, earlier: true)
    try await Task.sleep(for: .milliseconds(80))
    guard !model.busy, !present(a), !present(b) else { throw Failure("Early queue start") }

    // A busy independent job must keep every queue entry intact.
    let original = model.alert
    model.copies[volume] = CopyJob(id: volume, path: "other", control: DownloadControl())
    model.startCopyQueue()
    guard model.copyQueue.active == nil, !model.copyQueue.running,
      model.copyQueue.waiting.count == 3, model.alert != nil
    else { throw Failure("Started despite busy volume") }
    model.copies[volume] = nil
    model.alert = nil
    model.startCopyQueue()
    guard model.copyQueue.active?.id == b.id, let job = model.copies[volume] else {
      throw Failure("Wrong first queue item")
    }
    job.control.pause()
    try model.enqueue(d)
    try capture(CopyQueueSection(model: model).frame(width: 336).padding(12), "queue-running")
    model.copyQueue.pause()
    job.control.resume()
    try await settle()
    guard present(b), !present(a), !present(c), !present(d), model.alert == nil,
      model.copyQueue.waiting.map(\.id) == [a.id, c.id, d.id]
    else { throw Failure("Pause after current failed") }

    try Data("mine".utf8).write(to: path(c))
    model.startCopyQueue()
    try await settle()
    guard present(a), !present(d), model.alert != nil, !model.copyQueue.running,
      model.copyQueue.waiting.map(\.id) == [d.id],
      try Data(contentsOf: path(a)) == Data(contentsOf: path(b)),
      try Data(contentsOf: path(c)) == Data("mine".utf8)
    else { throw Failure("Queue did not stop after external edit") }
    model.alert = nil
    model.startCopyQueue()
    try await settle()
    guard present(d), model.copyQueue.isEmpty, model.alert == nil else {
      throw Failure("Explicit queue resume failed")
    }

    let stale = try await task("Session")
    try model.enqueue(stale)
    model.dropQueuedCopies(volume)
    guard model.copyQueue.isEmpty && !present(stale) else { throw Failure("Stale queue retained") }
    model.alert = original
    print(
      "PASS copy queue, no early start, busy, order, pause, external change, resume and release")
  }
#endif
