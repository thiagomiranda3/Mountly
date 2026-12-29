import Foundation
import Synchronization

/// The previous byte count excludes the current item. Its own counter
/// restarts at each phase. Only a successful return from send confirms
/// the batch, even after the last byte was read back.
package enum S3ReviewProgress: Sendable, Equatable {
  package struct Item: Sendable, Equatable {
    package let number: Int
    package let count: Int
    package let prior: Int64
    package let name: String
    package init(number: Int, count: Int, prior: Int64, name: String) {
      self.number = number
      self.count = count
      self.prior = prior
      self.name = name
    }

    func reporter(_ observe: (@Sendable (S3ReviewProgress) -> Void)?) -> UploadReporter? {
      guard let observe else { return nil }
      return UploadReporter(detailed: true) { sample in observe(.file(self, sample)) }
    }
  }
  case file(Item, UploadSample)
  case folder(Item)
  case checkingBatch
}

/// A confirmed selection authorizes one attempt. A lost response may
/// represent a committed object, so the caller must review again instead
/// of replaying an earlier approval or rolling back acknowledged keys.
package final class ReviewedS3Additions: Sendable {
  package let selection: S3AdditionSelection
  private let digests: [Int: Data]
  private let started = Mutex(false)

  init(selection: S3AdditionSelection, digests: [Int: Data]) {
    self.selection = selection
    self.digests = digests
  }

  private enum Result {
    case file(Entry)
    case marker(Data)
  }

  private func confirm(
    _ completed: [String: Result], control: DownloadControl
  ) async throws {
    let storage = selection.storage
    let token = selection.plan.destinationGeneration
    try selection.plan.checkSessions()
    try await selection.verifyLocal()
    // Check the exact name and all ancestors. One fresh listing per
    // directory also catches new case aliases without scanning all
    // siblings again for every uploaded file.
    var groups = [String: [String: String]]()
    for key in completed.keys {
      try Task.checkCancellation()
      var path = key
      while let leaf = path.remoteName {
        let parent = path.remoteParent
        let folded = TransferPreview.folded(leaf)
        if let prior = groups[parent]?[folded] {
          guard prior.utf8.elementsEqual(leaf.utf8) else { throw FolderComparison.changed }
          break
        }
        groups[parent, default: [:]][folded] = leaf
        path = parent
      }
    }
    storage.refresh()
    for (parent, children) in groups {
      try await control.checkpoint()
      let observed = try await storage.reviewedChildren(parent, session: token)
      var found = 0
      for (offset, current) in observed.enumerated() {
        if offset.isMultiple(of: 256) { try await control.checkpoint() }
        guard let name = children[TransferPreview.folded(current.name)] else { continue }
        guard name.utf8.elementsEqual(current.name.utf8) else { throw FolderComparison.changed }
        let key = parent.appendingRemote(name)
        switch completed[key] {
        case .file(let expected):
          guard current.matchesExactly(expected) else { throw FolderComparison.changed }
        case .marker(let stamp):
          try await control.checkpoint()
          guard current.directory, try await storage.markerProof(key, session: token) == stamp
          else { throw FolderComparison.changed }
        case nil:
          guard current.directory else { throw FolderComparison.changed }
        }
        found += 1
      }
      guard found == children.count else { throw FolderComparison.changed }
    }
    try selection.plan.checkSessions()
  }

  // An interrupted PUT can leave an object even when the server returned
  // no response. Read back exactly this key. Equal bytes cannot prove who
  // created it, so never accept the receipt or continue this batch.
  private func inspectUncertain(
    _ item: S3AdditionSelection.Item, control: DownloadControl
  ) async throws {
    let storage = selection.storage
    let token = selection.plan.destinationGeneration
    try control.checkReading()
    try selection.plan.checkSessions()
    let (name, entry) = try await storage.resolvedItem(item.key, fresh: true)
    guard name.utf8.elementsEqual(item.key.utf8), let entry, entry.directory == item.directory
    else { throw FolderComparison.changed }
    if item.directory {
      _ = try await storage.markerProof(item.key, session: token)
    } else {
      guard let expected = digests[item.index], entry.versioned, entry.size == item.size,
        try await Data(storage.verifyUpload(item.key, entry: entry)) == expected
      else { throw FolderComparison.changed }
    }
    try control.checkReading()
    let (after, latest) = try await storage.resolvedItem(item.key, fresh: true)
    guard after.utf8.elementsEqual(item.key.utf8), latest?.matchesExactly(entry) == true else {
      throw FolderComparison.changed
    }
    try selection.plan.checkSessions()
  }

  private func publish(
    _ item: S3AdditionSelection.Item, under parent: String, control: DownloadControl,
    reporter: UploadReporter?
  ) async throws -> Result {
    let storage = selection.storage
    let token = selection.plan.destinationGeneration
    guard let source = selection.plan.items[item.index].source else {
      throw FolderComparison.changed
    }
    let file = try selection.original(item)
    do {
      if item.directory {
        try await storage.apply(
          .mkdir, to: item.key, session: token, reviewedParent: parent, reviewedSource: source)
        return .marker(try await storage.markerProof(item.key, session: token))
      }
      guard let digest = digests[item.index],
        let published = try await storage.apply(
          .put(file, nil), to: item.key, expected: digest, session: token,
          progress: reporter, reviewedParent: parent, reviewedSource: source),
        published.versioned, published.size == item.size
      else { throw FolderComparison.changed }
      return .file(published)
    } catch let error as Failure
      where error.interrupted || [408, 502, 503, 504].contains(error.status)
    {
      do { try await inspectUncertain(item, control: control) } catch _ { throw error }
      throw Failure(
        L(
          "O conteúdo conferido está no S3, mas a autoria do envio é incerta. O lote foi interrompido."
        )
          + " · " + item.key, 502)
    }
  }

  @concurrent package func send(
    control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void = { _, _ in },
    observe: (@Sendable (S3ReviewProgress) -> Void)? = nil
  ) async throws {
    guard
      started.withLock({ used in
        guard !used else { return false }
        used = true
        return true
      })
    else { throw FolderComparison.changed }
    let plan = selection.plan
    let total = selection.bytes
    try await control.checkpoint()
    var sequence = control.pauseSequence
    try selection.checkVolume()
    try await plan.revalidate()
    var missing = Set(selection.items.lazy.filter(\.directory).map(\.key))
    var completed = [String: Result]()
    var done: Int64 = 0
    await progress(0, total)
    for item in selection.items {
      if item.directory && !selection.empty.contains(item.key) { continue }
      sequence = try await control.resumeReview(since: sequence) {
        if completed.isEmpty {
          try await plan.revalidate()
        } else {
          try await confirm(completed, control: control)
        }
      }
      var parent = item.key.remoteParent
      var ancestors = [String]()
      // Empty prefixes are implicit until their first object is created.
      // Every subsequent child requires its now existing parent on S3.
      while !parent.isEmpty && missing.contains(parent) {
        ancestors.append(parent)
        parent = parent.remoteParent
      }
      try plan.checkSessions()
      let step = S3ReviewProgress.Item(
        number: completed.count + 1, count: selection.files + selection.markers, prior: done,
        name: item.key.remoteName ?? item.key)
      if item.directory { observe?(.folder(step)) }
      completed[item.key] = try await publish(
        item, under: parent, control: control,
        reporter: item.directory ? nil : step.reporter(observe))
      if item.directory { missing.remove(item.key) } else { done += item.size }
      try plan.checkSessions()
      _ = try selection.original(item)
      for key in ancestors { missing.remove(key) }
      if item.size > 0 && done < total { await progress(done, total) }
    }
    guard missing.isEmpty, completed.count == selection.files + selection.markers,
      done == total
    else { throw FolderComparison.changed }
    observe?(.checkingBatch)
    #if DEBUG
      control.folderVerificationForTesting()
    #endif
    repeat {
      try await control.checkpoint()
      sequence = control.pauseSequence
      try await confirm(completed, control: control)
    } while try !control.ready(since: sequence)
    await progress(done, total)
  }
}
