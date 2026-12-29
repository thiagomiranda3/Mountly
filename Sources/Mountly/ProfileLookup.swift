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
