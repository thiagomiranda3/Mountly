import BadgeKit
import Foundation
import MountCore

/// No FileManager queries against the mount, remote stats or cache promotion.
extension Manager {
  func finderState(_ id: UUID, bridge: Bridge, paths: [String]) async throws -> [FinderMark] {
    try Task.checkCancellation()
    let storage = bridge.storage
    let generation = storage.sessionGeneration
    let journal = pendingGeneration(id)
    guard bridges[id] === bridge, let instance = mountInstances[id], storage.profile.id == id,
      paths.count <= VisibleItems.limit
    else { throw FinderSelection.invalid }

    let known = try await indicators.journal(
      storage, instance: instance, generation: generation, count: pending[id] ?? 0)
    let originals = await bridge.edits?.savedOriginals(paths) ?? []
    try Task.checkCancellation()
    guard bridges[id] === bridge, mountInstances[id] == instance, pendingGeneration(id) == journal,
      storage.sessionGeneration == generation
    else { throw FinderSelection.invalid }
    var states = FinderMarks()
    for path in originals { states[path] = .offline }
    for job in [copies[id], secondaryCopies[id]].compactMap({ $0 }) where job.indicating {
      for path in job.indicatorPaths { states[path] = .transfer }
    }
    if let uploads = uploads[id] {
      for job in uploads.values { states[job.path] = .transfer }
    }
    let drafts = bridge.edits?.drafts.review.paths ?? [:]
    let failures = bridge.storage.readActivity.interruptions
    for path in paths {
      states[path] = known[path]
      let visible = bridge.draftKey(path)
      if let i = drafts.index(forKey: visible), drafts[i].key.utf8.elementsEqual(visible.utf8) {
        states[path] = .pending
      }
      if ReadActivity.Interruption.contains(path, in: failures) { states[path] = .failure }
    }
    if let report = reports[id] {
      let wanted = Set(paths)
      for entry in report.entries where wanted.contains(entry.path) {
        switch entry.difference {
        case .conflict: states[entry.path] = .conflict
        case .send: states[entry.path] = .pending
        default: break
        }
      }
    }
    return paths.map { states[$0] }
  }

  func finderSummary(_ batch: FinderSelection.Batch) async throws -> String {
    let first = batch.first
    guard first.generation == first.bridge.storage.sessionGeneration else {
      throw FinderSelection.invalid
    }
    let marks = try await finderState(first.id, bridge: first.bridge, paths: Array(batch.paths))
    guard first.generation == first.bridge.storage.sessionGeneration else {
      throw FinderSelection.invalid
    }
    let counts = Dictionary(grouping: marks, by: { $0 }).mapValues(\.count)
    return FinderMark.allCases.reversed().compactMap { mark in
      guard let count = counts[mark] else { return nil }
      return L(mark.title) + (marks.count > 1 ? " · \(count)" : "")
    }.joined(separator: "\n")
  }
}

extension CopyJob {
  var indicating: Bool { !stopping && !paused && outcome == nil && !indicatorPaths.isEmpty }
}

extension FinderIndicators {
  @concurrent static func readJournal(_ storage: Storage, generation: UInt64) async throws
    -> FinderMarks
  {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      #if DEBUG
        try PendingMeter.readingIndicators?()
      #endif
      var states = FinderMarks()
      try Journal.finderMarks(storage, generation: generation) { path, conflict in
        states[path] = conflict ? .conflict : .pending
      }
      return states
    }
  }
}
