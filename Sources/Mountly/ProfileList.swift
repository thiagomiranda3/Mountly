import Foundation
import MountCore

/// Snapshot the exact list the editor opened. No passwords, session tokens
/// or keychain contents are copied into the list or the writer lock.
@MainActor final class ProfileList {
  let recoveryPanelID = UUID()
  private let defaults: UserDefaults
  private let folder: URL
  private var original: Data?
  private var record: ConnectionRecord?
  private var unsupported = false
  var canReview: Bool { error == Self.invalid && record != nil && !unsupported }
  var canExport: Bool { error == Self.invalid && original != nil }
  nonisolated static var mismatch: Failure {
    Failure(L("A conexão mudou. Abra novamente os detalhes antes de continuar."))
  }
  private(set) var error: String?
  private(set) var summaries = [Summary]()

  nonisolated private static var invalid: String {
    L("A lista de conexões não pôde ser lida por inteiro. Preserve o original antes de restaurar.")
  }
  private static var changed: String {
    L("A lista de conexões mudou. Recarregue para usar a versão mais recente.")
  }

  init(defaults: UserDefaults, folder: URL) {
    self.defaults = defaults
    self.folder = folder
    if let value = defaults.object(forKey: "profiles") {
      guard let data = value as? Data else {
        unsupported = true
        error = Self.invalid
        return
      }
      original = data
    }
    do {
      record = try ConnectionRecord.read(in: folder)
      if let record, record.preparing != nil || record.current != original {
        throw Self.mismatch
      }
      let list = try original.map(Self.decode) ?? []
      if record == nil, let original {
        // Adopt a legacy index only if the complete payload consists of
        // known menu fields. Never persist unknown data from preferences.
        let keys = Set(Summary.CodingKeys.allCases.map(\.rawValue))
        guard let rows = try JSONSerialization.jsonObject(with: original) as? [[String: Any]],
          rows.count == list.count, rows.allSatisfy({ keys.isSuperset(of: $0.keys) })
        else { throw Self.mismatch }
        try ConnectionRecord.locked(in: folder) {
          try checkOriginal()
          let accepted = ConnectionRecord(current: original)
          try accepted.save(in: folder)
          record = accepted
        }
      }
      summaries = list
    } catch { self.error = Self.invalid }
  }

  nonisolated private static func decode(_ data: Data) throws -> [Summary] {
    let list = try JSONDecoder().decode([Summary].self, from: data)
    var ids = Set<UUID>()
    var names = Set<String>()
    for item in list {
      guard ids.insert(item.id).inserted, names.insert(item.name.lowercased()).inserted,
        Profile.validName(item.name)
      else { throw Failure(invalid) }
    }
    return list
  }

  private func checkPreferences() throws {
    let current = defaults.object(forKey: "profiles")
    guard !unsupported,
      (current == nil && original == nil) || (original != nil && (current as? Data) == original)
    else {
      error = Self.changed
      throw Failure(Self.changed)
    }
  }

  private func checkOriginal() throws {
    try checkPreferences()
    do {
      guard try ConnectionRecord.read(in: folder) == record else { throw Failure(Self.changed) }
    } catch {
      self.error = Self.changed
      throw Failure(Self.changed)
    }
  }

  func check() throws {
    if let error { throw Failure(error) }
    try checkOriginal()
  }

  /// A local commit may have replaced the record during the disk read.
  /// Refuse the obsolete operation without marking the newer list broken.
  func checkForRead() async throws {
    try Task.checkCancellation()
    if let error { throw Failure(error) }
    try checkPreferences()
    let expected = record
    let unchanged = try await ProfileLookup.current(expected, in: folder)
    try Task.checkCancellation()
    if let error { throw Failure(error) }
    guard expected == record else { throw Self.mismatch }
    try checkPreferences()
    guard unchanged else {
      error = Self.changed
      throw Failure(Self.changed)
    }
  }

  private func commit(_ data: Data, summaries: [Summary]) {
    defaults.set(data, forKey: "profiles")
    original = data
    self.summaries = summaries
    error = nil
    let final = ConnectionRecord(current: data)
    do {
      try final.save(in: folder)
      record = final
    } catch {
      // The durable preparation and the preferences already agree on
      // the new data. Do not tell the user to repeat a completed change.
      record = try? ConnectionRecord.read(in: folder)
      if record != final { self.error = Self.invalid }
    }
  }

  /// Publish the intent before touching the Keychain. If the process dies,
  /// the saved account revision can distinguish both sides of the edit.
  func replace(
    _ updated: [Summary], checking: () throws -> Void = {}, action: () throws -> Void
  ) throws {
    try check()
    let data = try JSONEncoder().encode(updated)
    guard try Self.decode(data) == updated else { throw Failure(Self.invalid) }
    try ConnectionRecord.locked(in: folder) {
      try check()
      // Observe pending data after any credential read and before publishing
      // even a tentative change. A refused edit must leave no new receipt.
      try checking()
      let prepared = ConnectionRecord(current: original, preparing: data)
      try prepared.save(in: folder)
      record = prepared
      do {
        try action()
      } catch {
        let previous = ConnectionRecord(current: original)
        do {
          try previous.save(in: folder)
          record = previous
        } catch { self.error = Self.invalid }
        throw error
      }
      // A writer from an older build may not honor the directory lock.
      // Keep the intent for explicit reconciliation in that case.
      try checkOriginal()
      commit(data, summaries: updated)
    }
  }

  struct ReviewPlan: Sendable {
    let rows: [Summary]
    let old: [UUID: Summary]
    let new: [UUID: Summary]
    let preparing: Bool
  }

  @concurrent private static func plan(_ expected: ConnectionRecord) async throws -> ReviewPlan {
    try Task.checkCancellation()
    let before = try expected.current.map(Self.decode) ?? []
    let after = try expected.preparing.map(Self.decode) ?? before
    let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
    return ReviewPlan(
      rows: before + after.filter { old[$0.id] == nil }, old: old,
      new: Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) }),
      preparing: expected.preparing != nil)
  }

  @concurrent private static func encodedList(_ reviewed: [Summary]) async throws -> Data {
    try Task.checkCancellation()
    let data = try JSONEncoder().encode(reviewed)
    guard try decode(data) == reviewed else { throw Self.mismatch }
    return data
  }

  /// The initial review and the check under the writer lease read the
  /// same sealed IDs. A damaged preference never supplies a Keychain ID.
  func review() async throws -> [Summary] {
    try Task.checkCancellation()
    try checkPreferences()
    guard canReview, let expected = record else { throw Self.mismatch }
    let plan = try await Self.plan(expected)
    try await checkReview(expected)
    func demos() throws -> [UUID: Data] {
      var result = [UUID: Data]()
      for row in plan.rows where row.kind == .demo {
        if let item = defaults.object(forKey: row.id.uuidString) {
          guard let data = item as? Data else { throw Self.mismatch }
          result[row.id] = data
        }
      }
      return result
    }
    let local = try demos()
    let selected = try await ProfileLookup.recover(plan, demos: local)
    try await checkReview(expected)
    guard try demos() == local else { throw Self.mismatch }
    return selected
  }

  private func checkReview(_ expected: ConnectionRecord) async throws {
    let same = try await ProfileLookup.current(expected, in: folder)
    try Task.checkCancellation()
    try checkPreferences()
    guard canReview, record == expected else { throw Self.mismatch }
    if !same {
      error = Self.changed
      throw Failure(Self.changed)
    }
  }

  func exportOriginal(to url: URL, in destination: LocalCopyFolder) async throws
    -> ConnectionRecord.ExportedOriginal
  {
    try checkPreferences()
    guard canExport, let original else { throw Self.mismatch }
    let saved = try await ConnectionRecord.ExportedOriginal.save(original, to: url, in: destination)
    try Task.checkCancellation()
    try checkPreferences()
    guard canExport, self.original == original else { throw Self.mismatch }
    return saved
  }

  func restore(
    _ reviewed: [Summary], preserving copy: ConnectionRecord.ExportedOriginal?,
    beforeCommit: () throws -> Void = {}
  ) async throws {
    let data = try await Self.encodedList(reviewed)
    let reservation = try await ConnectionRecord.reserve(in: folder)
    defer { reservation.finish() }
    if let original {
      guard let copy else { throw Self.mismatch }
      try await copy.verify(original)
    } else if copy != nil {
      throw Self.mismatch
    }
    guard try await review() == reviewed else { throw Self.mismatch }
    try Task.checkCancellation()
    try beforeCommit()
    try checkOriginal()
    try copy?.validate()
    try reservation.validate(in: folder)
    // Keep the final index/preference update together on the main actor.
    try ConnectionRecord(current: data).save(in: folder)
    defaults.set(data, forKey: "profiles")
    original = data
    record = ConnectionRecord(current: data)
    summaries = reviewed
    error = nil
  }
}
