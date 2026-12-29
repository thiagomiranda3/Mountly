import BadgeKit
import Foundation
import MountCore

/// No FileManager queries against the mount, remote stats or cache promotion.
extension Manager {
  func finderState(_ id: UUID, bridge: Bridge, paths: [String]) async throws -> [FinderMark] {
    let profile = bridge.storage.profile
    guard bridges[id] === bridge, mounts[id] != nil, profile.id == id,
      paths.count <= VisibleItems.limit
    else { throw FinderSelection.invalid }

    let known = await indicators.journal(profile, count: pending[id] ?? 0)
    let originals = await bridge.edits?.savedOriginals(paths) ?? []
    try Task.checkCancellation()
    guard bridges[id] === bridge, mounts[id] != nil else { throw FinderSelection.invalid }
    var states = FinderMarks()
    for path in originals { states[path] = .offline }
    for job in [copies[id], secondaryCopies[id]].compactMap({ $0 }) where job.indicating {
      for path in job.indicatorPaths { states[path] = .transfer }
    }
    if let uploads = uploads[id] {
      for job in uploads.values { states[job.path] = .transfer }
    }
    let drafts = bridge.edits?.drafts.review.paths ?? [:]
    let failure = bridge.storage.readActivity.interruption
    for path in paths {
      states[path] = known[path]
      let visible = bridge.draftKey(path)
      if let i = drafts.index(forKey: visible), drafts[i].key.utf8.elementsEqual(visible.utf8) {
        states[path] = .pending
      }
      if failure?.matches(path) == true { states[path] = .failure }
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
  @concurrent static func readJournal(_ profile: Profile) async throws -> FinderMarks {
    var states = FinderMarks()
    for folder in try Journal.pending(profile.id).prefix(512) {
      if Task.isCancelled { break }
      guard let item = try? PendingUpload(folder: folder), item.matches(profile) else { continue }
      states[item.path] = item.state == "conflict" ? .conflict : .pending
    }
    return states
  }
}
