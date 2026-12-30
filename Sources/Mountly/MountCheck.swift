import Foundation
import MountCore

/// One preference per disk. The previous Bool still means a full review.
/// A saved-list preference can never fall back to a broader review.
enum MountCheck: Equatable {
  case off, full
  case saved(OfflineSelectionReference)
  case prepare(OfflineSelectionReference)
  case invalid

  // A legacy list reference always means metadata only. Deleting,
  // replacing or disabling that list also removes its download consent.
  private struct DownloadChoice: Codable {
    let prepareOriginalsV1: OfflineSelectionReference
  }

  var reference: OfflineSelectionReference? {
    switch self {
    case .saved(let item), .prepare(let item): item
    default: nil
    }
  }

  var downloads: Bool {
    if case .prepare = self { return true }
    return false
  }

  var encoded: Data? {
    switch self {
    case .saved(let reference):
      try? PropertyListEncoder().encode(reference)
    case .prepare(let reference):
      try? PropertyListEncoder().encode(DownloadChoice(prepareOriginalsV1: reference))
    default: nil
    }
  }

  static func key(_ id: UUID) -> String { "compare-" + id.uuidString }

  init(_ raw: Any?) {
    if let bytes = raw as? Data {
      self = .invalid
      guard bytes.count <= 512 else { return }
      let decoder = PropertyListDecoder()
      if let item = try? decoder.decode(OfflineSelectionReference.self, from: bytes) {
        if item.isValid { self = .saved(item) }
      } else if let choice = try? decoder.decode(DownloadChoice.self, from: bytes),
        choice.prepareOriginalsV1.isValid
      {
        self = .prepare(choice.prepareOriginalsV1)
      }
    } else if let enabled = raw as? Bool {
      self = enabled ? .full : .off
    } else {
      self = raw == nil ? .off : .invalid
    }
  }

  var usesList: Bool {
    switch self {
    case .off, .full: false
    case .saved, .prepare, .invalid: true
    }
  }
}

enum ListCheckStatus {
  case checking, skippedNetwork, skippedBusy, incomplete
  case downloading(files: Int, bytes: Int64)
  case finished(SavedOfflineSelection, OfflineVersionReport.Summary)

  var preparedAt: Date? {
    if case .finished(_, let summary) = self, case .prepared = summary.preparation {
      return summary.completedAt
    }
    return nil
  }
}

extension Manager {
  func mountCheck(_ id: UUID) -> MountCheck {
    MountCheck(Self.defaults.object(forKey: MountCheck.key(id)))
  }

  func setMountCheck(_ id: UUID, to choice: MountCheck) {
    let key = MountCheck.key(id)
    switch choice {
    case .off: Self.defaults.removeObject(forKey: key)
    case .full:
      guard !mountCheck(id).usesList else { return }
      Self.defaults.set(true, forKey: key)
    case .saved(let reference), .prepare(let reference):
      let previous = mountCheck(id)
      if choice.downloads {
        guard previous == .saved(reference), bridges[id]?.storage.profile.kind.web == true
        else { return }
      } else {
        guard previous == .off || previous == .prepare(reference) else { return }
      }
      guard let bytes = choice.encoded, MountCheck(bytes) == choice else { return }
      Self.defaults.set(bytes, forKey: key)
    case .invalid: return
    }
    clearListCheck(id)
    objectWillChange.send()
  }

  func clearListCheck(_ id: UUID) {
    listCheckJobs.removeValue(forKey: id)?.cancel()
    if listChecks[id] != nil { listChecks[id] = nil }
  }

  func prioritizeForeground<T>(_ jobs: [UUID: T]) {
    guard !listCheckJobs.isEmpty else { return }
    for id in listCheckJobs.keys.filter({ jobs[$0] != nil }) { yieldListCheck(id) }
  }

  func yieldListCheck(_ id: UUID) {
    guard let job = listCheckJobs.removeValue(forKey: id) else { return }
    job.cancel()
    listChecks[id] = .skippedBusy
  }

  private var allowedForListCheck: Bool {
    #if DEBUG
      if let simulatedNetwork, CommandLine.arguments.contains("--smoke-test") {
        return simulatedNetwork.standard
      }
    #endif
    return sessionEvents?.conditions(ssid: nil, vpn: false)?.standard == true
  }

  /// Called once, after attach or an explicit reconnect. There is no timer
  /// and no retry on a network change. Do not mark the mount busy.
  func checkAfterConnecting(_ id: UUID, bridge: Bridge) {
    guard let session = bridge.edits, bridges[id] === bridge else { return }
    let scope = mountCheck(id)
    clearListCheck(id)
    guard scope != .off, scope != .invalid, let origin = try? MountedOrigin(self, id: id),
      let generation = origin.generation else { return }
    if scope == .full {
      Task { @MainActor in
        guard (try? origin.requireMounted(self)) != nil, mountCheck(id) == .full else { return }
        verifyServer(id)
      }
      return
    }
    guard let reference = scope.reference else { return }
    listChecks[id] = .checking
    listCheckJobs[id] = Task(priority: .utility) { @MainActor [weak self] in
      guard let self, !Task.isCancelled else { return }
      defer {
        // Cancellation always removes the old entry first. A later mount
        // may already have installed a different task for this profile.
        if !Task.isCancelled { listCheckJobs[id] = nil }
      }
      do {
        try origin.requireMounted(self)
        guard mountCheck(id) == scope else {
          listChecks[id] = nil
          return
        }
        guard allowedForListCheck else {
          listChecks[id] = .skippedNetwork
          return
        }
        guard canReviewPending(id) else {
          listChecks[id] = .skippedBusy
          return
        }
        let result = try await session.checkSavedVersions(
          reference, generation: generation, prepare: scope.downloads
        ) { @MainActor [weak self] files, bytes in
          guard let self, mountCheck(id) == scope, allowedForListCheck, canReviewPending(id)
          else { throw CancellationError() }
          try origin.requireMounted(self)
          listChecks[id] = .downloading(files: files, bytes: bytes)
        }
        try origin.requireMounted(self)
        guard mountCheck(id) == scope else {
          listChecks[id] = nil
          return
        }
        if let result {
          listChecks[id] = .finished(result.item, result.summary)
        } else {
          listChecks[id] = .skippedBusy
        }
      } catch {
        guard !Task.isCancelled else { return }
        listChecks[id] = error is CancellationError ? .skippedBusy : .incomplete
      }
    }
  }
}
