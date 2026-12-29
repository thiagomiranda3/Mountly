import Foundation
import MountCore

/// Keep Keychain and disk reads out of the main actor. The main actor
/// still decides whether the result belongs to the current profile list.
enum ProfileLookup {
  #if DEBUG
    @TaskLocal static var reading: (@Sendable () throws -> Void)?
  #endif

  @concurrent static func account(_ summary: Summary, demo: Data?) async throws -> Account {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) {
      try Task.checkCancellation()
      #if DEBUG
        try reading?()
      #endif
      try Task.checkCancellation()
      if summary.kind == .demo {
        guard let demo else { throw Failure(L("Item não encontrado.")) }
        return Account(try JSONDecoder().decode(Profile.self, from: demo))
      }
      return try Account.load(summary.id)
    }
  }

  @concurrent static func recover(
    _ plan: ProfileList.ReviewPlan, demos: [UUID: Data]
  ) async throws -> [Summary] {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) {
      try Task.checkCancellation()
      #if DEBUG
        try reading?()
      #endif
      var selected = [Summary]()
      for row in plan.rows {
        try Task.checkCancellation()
        let profile: Profile?
        if row.kind == .demo {
          profile = try demos[row.id].map { try JSONDecoder().decode(Profile.self, from: $0) }
        } else {
          profile = try Account.savedProfile(row.id)
        }
        guard let profile else {
          guard plan.preparing, plan.old[row.id] == nil || plan.new[row.id] == nil else {
            throw ProfileList.mismatch
          }
          continue
        }
        let saved = Summary(profile)
        guard saved.id == row.id, saved.kind == row.kind,
          plan.old[row.id]?.matches(profile) == true || plan.new[row.id]?.matches(profile) == true
        else { throw ProfileList.mismatch }
        selected.append(saved)
      }
      return selected
    }
  }

  @concurrent static func archive(
    _ records: [SettingsArchive.Connection], _ settings: [String: Int]
  ) async throws -> SettingsArchive {
    try Task.checkCancellation()
    return try SettingsArchive(connections: records, performance: settings)
  }

  @concurrent static func save(_ archive: SettingsArchive, to file: ExportFile) async throws {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Task.checkCancellation()
      try archive.save(file)
    }
  }

  @concurrent static func loadBackup(_ file: URL) async throws -> SettingsArchive {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Task.checkCancellation()
      return try SettingsArchive.open(file)
    }
  }

  @concurrent static func current(_ expected: ConnectionRecord?, in folder: URL) async throws
    -> Bool
  {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .userInitiated)) {
      try Task.checkCancellation()
      do { return try ConnectionRecord.read(in: folder) == expected } catch { return false }
    }
  }
}

extension Manager {
  func requireCurrentProfile(_ profile: Profile) async throws {
    try await checkProfilesForRead()
    try Task.checkCancellation()
    guard profiles.first(where: { $0.id == profile.id })?.matches(profile) == true else {
      throw ProfileList.mismatch
    }
  }

  /// Editing and creating a scoped connection both start from the same
  /// unmounted profile. A mount can begin while Keychain is responding.
  func accountForUnmountedProfile(_ summary: Summary) async throws -> Account {
    func available() -> Bool {
      mounts[summary.id] == nil && working[summary.id] == nil && unconfirmed[summary.id] == nil
    }
    guard available() else { throw Failure(L("Volume ocupado.")) }
    let account = try await accountForRead(summary)
    try Task.checkCancellation()
    guard available() else { throw Failure(L("Volume ocupado.")) }
    return account
  }

  func accountForRead(_ summary: Summary) async throws -> Account {
    let expected = profileList
    try await checkProfilesForRead()
    guard expected === profileList, let stored = profiles.first(where: { $0.id == summary.id }),
      stored.kind == summary.kind, summary.revision == nil || stored.revision == summary.revision
    else { throw ProfileList.mismatch }
    let demo = summary.kind == .demo ? Self.defaults.data(forKey: summary.id.uuidString) : nil
    let value = try await ProfileLookup.account(summary, demo: demo)
    try Task.checkCancellation()
    guard expected === profileList else { throw ProfileList.mismatch }
    try await checkProfilesForRead()
    guard expected === profileList, stored.matches(value.profile), profiles.contains(stored)
    else { throw ProfileList.mismatch }
    return value
  }
}
