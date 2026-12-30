import Foundation
import MountCore

extension Manager {
  private func requireEjected(_ summary: Summary) throws {
    let id = summary.id
    guard profiles.contains(summary), profileIssue == nil, mounts[id] == nil, bridges[id] == nil,
      unconfirmed[id] == nil
    else { throw Failure(L("Volume ocupado.")) }
  }

  func readStoredOriginals(_ summary: Summary) async throws -> StoredOriginals {
    try requireEjected(summary)
    let profile = try await accountForUnmountedProfile(summary).profile
    let catalog = try await StoredOriginals.read(profile)
    try await requireCurrentProfile(profile)
    try requireEjected(summary)
    return catalog
  }

  private func storedProfile(_ summary: Summary, catalog: StoredOriginals) async throws -> Profile {
    try requireEjected(summary)
    let current = try await accountForRead(summary).profile
    try requireEjected(summary)
    guard catalog.matches(current) else { throw ProfileList.mismatch }
    try Task.checkCancellation()
    return current
  }

  /// Keep a new mount out of this one disk until the view finishes its
  /// on-demand audit or leaves the screen. Other disks stay available.
  func auditStoredOriginals(
    _ selection: StoredOriginals.Selection, from catalog: StoredOriginals, profile summary: Summary,
    progress: @escaping @Sendable (EditSession.OfflineAudit) -> Void = { _ in }
  ) async throws -> StoredOriginals.Audit {
    let id = summary.id
    guard catalog.profile == id, canReviewPending(id) else { throw Failure(L("Volume ocupado.")) }
    try requireEjected(summary)
    let status = L("Conferindo os blocos…")
    working[id] = status
    defer { if working[id] == status { working[id] = nil } }
    let profile = try await storedProfile(summary, catalog: catalog)
    let result = try await catalog.audit(selection, progress: progress)
    try await requireCurrentProfile(profile)
    try requireEjected(summary)
    return result
  }

  @discardableResult
  func recreateStoredTable(
    _ item: StoredOriginals.Item, from catalog: StoredOriginals, profile summary: Summary,
    progress: @escaping @MainActor (Double) -> Void,
    finished: @escaping @MainActor () -> Void
  ) -> Task<Void, Never>? {
    let id = summary.id
    guard item.canRecreateTable, id == catalog.profile else { return nil }
    return runRecovery(id, requiresMount: false) { [self] in
      let phase = L("Recriando tabela de blocos…")
      working[id] = phase
      defer { if working[id] == phase { working[id] = nil } }
      let current = try await storedProfile(summary, catalog: catalog)
      try await requireCurrentProfile(current)
      try requireEjected(summary)
      let updates = LatestUpdate<Double>(spacingMS: 150, progress)
      defer { updates.finish() }
      try await catalog.recreateMissingTable(item, progress: updates.submit)
      finished()
    }
  }

  @discardableResult
  func saveStoredOriginal(
    _ item: StoredOriginals.Item, from catalog: StoredOriginals,
    profile summary: Summary, choosing panel: any MountFilePanel, recoverWhole: Bool = false,
    progress: @escaping @MainActor (StoredOriginals.FileProgress) -> Void = { _ in },
    saved: @escaping @MainActor (URL) -> Void = { _ in }
  ) -> Task<Void, Never>? {
    guard !recoverWhole || item.canTryWholeFile else { return nil }
    return saveStored(catalog, profile: summary, choosing: panel) { destination, parent in
      let updates = LatestUpdate<StoredOriginals.FileProgress>(spacingMS: 150, progress)
      defer { updates.finish() }
      if recoverWhole {
        try await catalog.recoverWholeFile(
          item, to: destination, in: parent, progress: updates.submit)
      } else {
        try await catalog.export(
          item, to: destination, in: parent, progress: updates.submit)
      }
      saved(destination)
    }
  }

  @discardableResult
  func saveStoredFolder(
    _ selection: StoredOriginals.Selection, from catalog: StoredOriginals,
    profile summary: Summary, choosing panel: any MountFilePanel,
    saved: @escaping @MainActor (URL) -> Void = { _ in }
  ) -> Task<Void, Never>? {
    guard selection.count > 0 else { return nil }
    return saveStored(catalog, profile: summary, choosing: panel) { [self] destination, parent in
      guard let job = reserveCopy(for: summary.id, display: L("Originais no Mac"), indicators: [])
      else { throw Failure(L("Volume ocupado.")) }
      let receipt = summary.kind == .crypt ? summary.name : destination.lastPathComponent
      await executeCopy(job, receipt: receipt) { control, progress in
        try await catalog.exportFolder(
          selection, to: destination, in: parent, control: control, progress: progress)
        saved(destination)
      }
    }
  }

  private func saveStored(
    _ catalog: StoredOriginals, profile summary: Summary, choosing panel: any MountFilePanel,
    operation: @escaping @MainActor (URL, LocalCopyFolder) async throws -> Void
  ) -> Task<Void, Never>? {
    guard summary.id == catalog.profile, canReviewPending(summary.id) else { return nil }
    return savePending(panel, id: summary.id) { [self] destination, parent in
      _ = try await storedProfile(summary, catalog: catalog)
      try await operation(destination, parent)
    }
  }
}
