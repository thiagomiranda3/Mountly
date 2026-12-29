import Foundation

extension TransferPreview {
  package var offersDownload: Bool {
    guard case .remote = source, case .local = destination else { return false }
    return creations > 0
  }

  /// Match indices in the immutable preview, never paths supplied by a
  /// caller. Explicitly empty filters must not expand to the full tree.
  @concurrent package func selectAdditions(_ matching: [Int]? = nil) async throws
    -> AdditionSelection
  {
    guard case .remote(let storage, let root) = source, case .local(let url) = destination,
      creations > 0
    else { throw FolderComparison.changed }
    let indices = try creationIndices(matching)
    var folders = 0
    var bytes: Int64 = 0
    var weakBytes: Int64 = 0
    for index in indices {
      try Task.checkCancellation()
      let item = items[index]
      guard let entry = item.source else { throw FolderComparison.changed }
      _ = try pathParts(root.appendingRemote(item.id))
      if entry.directory {
        folders += 1
      } else {
        bytes += entry.size
        if !entry.versioned && storage.profile.kind != .demo { weakBytes += entry.size }
      }
    }
    return AdditionSelection(
      plan: self, storage: storage, source: root, target: url, indices: indices,
      folders: folders, bytes: bytes, weakBytes: weakBytes)
  }

  func creationIndices(_ matching: [Int]?) throws -> [Int] {
    try checkSessions()
    let selected = matching.map { Set($0) }
    var ancestors = Set<String>()
    var indices = [Int]()
    // A descendant is always later than its parent in this breadth-first
    // preview. Include missing ancestors but no unrelated siblings.
    for index in items.indices.reversed() {
      try Task.checkCancellation()
      let item = items[index]
      guard item.action == .create, item.source != nil,
        selected?.contains(index) != false || ancestors.contains(item.id)
      else { continue }
      indices.append(index)
      if selected != nil { ancestors.insert(item.id.remoteParent) }
    }
    guard !indices.isEmpty else { throw Failure(L("Nenhum item novo selecionado."), 400) }
    return indices.reversed()
  }
}

/// Only metadata until the user explicitly authorizes reading weak versions.
package struct AdditionSelection: Sendable {
  let plan: TransferPreview
  package let storage: Storage
  package let source: String
  package let target: URL
  let indices: [Int]
  package let folders: Int
  package let bytes: Int64
  package let weakBytes: Int64
  package var files: Int { indices.count - folders }
  package var indicators: [String] {
    indices.prefix(256).map { source.appendingRemote(plan.items[$0].id) }
  }
  package var count: Int { indices.count }
  package func paths(_ page: Range<Int>) -> [String] {
    indices[page.clamped(to: indices.indices)].map { plan.items[$0].id }
  }

  @concurrent package func prepare(
    progress: @Sendable (Int, Int) async -> Void = { _, _ in }
  ) async throws -> ReviewedAdditions {
    try await plan.revalidate()
    try AdditionWorkspace.validate(plan, at: target, bytes: bytes)
    var weak = [Int: Data]()
    for (offset, index) in indices.enumerated() {
      try plan.checkSessions()
      let item = plan.items[index]
      guard let entry = item.source, !entry.directory, !entry.versioned,
        storage.profile.kind != .demo
      else { continue }
      let path = source.appendingRemote(item.id)
      weak[index] = try await Data(storage.verifyUpload(path, entry: entry))
      if offset.isMultiple(of: 32) { await progress(offset + 1, count) }
    }
    if !weak.isEmpty { try await plan.revalidate() }
    try plan.checkSessions()
    return ReviewedAdditions(selection: self, weak: weak)
  }
}

package struct ReviewedAdditions: Sendable {
  package let selection: AdditionSelection
  let weak: [Int: Data]

  /// A weak timestamp cannot vouch for bytes. Compare a fresh read at
  /// review, the actual transfer and an independent read before release.
  private func verifyWeak(_ control: DownloadControl) async throws {
    let plan = selection.plan
    for (index, expected) in weak {
      try await control.checkpoint()
      try plan.checkSessions()
      let item = plan.items[index]
      let path = selection.source.appendingRemote(item.id)
      guard let entry = item.source,
        try await Data(selection.storage.verifyUpload(path, entry: entry)) == expected
      else { throw FolderComparison.changed }
    }
  }

  @concurrent package func copy(
    control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws {
    let sequence = control.pauseSequence
    try await control.checkpoint()
    try await selection.plan.revalidate()
    try await publish(control: control, since: sequence, progress: progress)
  }

  fileprivate func publish(
    control: DownloadControl, since sequence: UInt64,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let plan = selection.plan
    let storage = selection.storage
    let total = selection.bytes
    var reviewedAt = sequence
    try await control.checkpoint()
    try plan.checkSessions()
    var batch = try AdditionWorkspace(plan, at: selection.target, bytes: total)
    defer { batch.clean() }
    var done: Int64 = 0
    await progress(0, total)
    var lastUpdate = ContinuousClock.now
    var sentFirstFile = false
    for index in selection.indices {
      let item = plan.items[index]
      guard let entry = item.source, !entry.directory else { continue }
      reviewedAt = try await control.resumeReview(since: reviewedAt) {
        try await plan.revalidate(omitting: batch.entry())
      }
      try plan.checkSessions()
      let offset = done
      let result = try await storage.stageAddition(
        selection.source.appendingRemote(item.id), entry: entry, at: batch.item(index),
        in: batch.handle,
        control: control
      ) { value, size in
        if value > 0 && value < size { await progress(offset + value, total) }
      }
      try batch.record(index, stamp: result.stamp)
      if let expected = weak[index], expected != result.digest { throw FolderComparison.changed }
      done += entry.size
      // Thousands of tiny files should not schedule thousands of main
      // actor hops. The first positive count and completion always pass.
      if done > 0 && done < total
        && (!sentFirstFile || lastUpdate.duration(to: .now) >= .milliseconds(150))
      {
        await progress(done, total)
        sentFirstFile = true
        lastUpdate = .now
      }
    }

    // No public name until every staged file and both trees are verified.
    repeat {
      try await control.checkpoint()
      reviewedAt = control.pauseSequence
      try await verifyWeak(control)
      try await plan.revalidate(omitting: batch.entry())
      try batch.verify()
      #if DEBUG
        control.folderVerificationForTesting()
      #endif
    } while try !control.ready(since: reviewedAt)
    for index in selection.indices {
      // After a partial publication, our own additions change the target.
      // Refresh the source at resume and keep checking destination identities
      // and exclusive installation for every remaining name.
      reviewedAt = try await control.resumeReview(since: reviewedAt) {
        try await verifyWeak(control)
        try await plan.revalidateSource()
      }
      try plan.checkSessions()
      try batch.publish(index, plan.items[index])
    }
    await progress(done, total)
  }
}

extension QueuedAdditions {
  @concurrent package func copy(
    using storage: Storage, control: DownloadControl,
    ready: @Sendable ([String]) async -> Void = { _ in },
    progress: @Sendable (Int64, Int64) async -> Void = { _, _ in }
  ) async throws {
    let sequence = control.pauseSequence
    try await control.checkpoint()
    // Restoring the review already fetched and verified both trees.
    let review = try await restore(using: storage)
    try await control.checkpoint()
    await ready(review.selection.indicators)
    try await review.publish(control: control, since: sequence, progress: progress)
  }
}
