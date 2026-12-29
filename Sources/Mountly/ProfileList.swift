import Foundation
import MountCore

/// Snapshot the exact list the editor opened. No passwords, session tokens
/// or keychain contents are copied into the list or the writer lock.
@MainActor final class ProfileList {
  private let defaults: UserDefaults
  private let folder: URL
  private var original: Data?
  private var record: ConnectionRecord?
  private var unsupported = false
  var canReview: Bool { error == Self.invalid && record != nil && !unsupported }
  var canExport: Bool { error == Self.invalid && original != nil }
  static var mismatch: Failure {
    Failure(L("A conexão mudou. Abra novamente os detalhes antes de continuar."))
  }
  private(set) var error: String?
  private(set) var summaries = [Summary]()

  private static var invalid: String {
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

  private static func decode(_ data: Data) throws -> [Summary] {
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
  func replace(_ updated: [Summary], action: () throws -> Void) throws {
    try check()
    let data = try JSONEncoder().encode(updated)
    guard try Self.decode(data) == updated else { throw Failure(Self.invalid) }
    try ConnectionRecord.locked(in: folder) {
      try check()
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

  /// Explicit user action only. Never enumerate the Keychain. Read the
  /// exact IDs in the sealed menu, never IDs from a damaged preference.
  func review() throws -> [Summary] {
    try checkOriginal()
    guard canReview, let record else { throw Self.mismatch }
    let before = try record.current.map(Self.decode) ?? []
    let after = try record.preparing.map(Self.decode) ?? before
    let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
    let new = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
    var selected = [Summary]()
    for row in before + after.filter({ old[$0.id] == nil }) {
      let profile: Profile?
      if row.kind == .demo {
        profile = try defaults.object(forKey: row.id.uuidString).map {
          guard let data = $0 as? Data else { throw Self.mismatch }
          return try JSONDecoder().decode(Profile.self, from: data)
        }
      } else {
        profile = try Account.savedProfile(row.id)
      }
      guard let profile else {
        // Only a staged creation or deletion can explain an absent item.
        guard record.preparing != nil, old[row.id] == nil || new[row.id] == nil else {
          throw Self.mismatch
        }
        continue
      }
      let saved = Summary(profile)
      guard saved.id == row.id, saved.kind == row.kind,
        old[row.id]?.matches(profile) == true || new[row.id]?.matches(profile) == true
      else { throw Self.mismatch }
      selected.append(saved)
    }
    return selected
  }

  func exportOriginal(to url: URL) throws {
    try checkPreferences()
    var fs = statfs()
    guard canExport, let original, url.isFileURL,
      statfs(url.deletingLastPathComponent().path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0
    else { throw Failure(L("Escolha uma pasta local para guardar a lista original.")) }
    let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure(L("Escolha um nome novo para a cópia.")) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    try file.write(contentsOf: original)
    try ConnectionRecord.synchronizeExport(fd, parent: url.deletingLastPathComponent())
    try file.seek(toOffset: 0)
    guard try file.readToEnd() ?? Data() == original else { throw Self.mismatch }
  }

  func restore(_ reviewed: [Summary], preserving file: URL?) throws {
    try ConnectionRecord.locked(in: folder) {
      guard try review() == reviewed else { throw Self.mismatch }
      if let original {
        guard let file, file.isFileURL else { throw Self.mismatch }
        // The user may replace or move the export before confirming.
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Self.mismatch }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        var fs = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
          info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size == original.count,
          fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
          try input.readToEnd() ?? Data() == original
        else { throw Self.mismatch }
      }
      let data = try JSONEncoder().encode(reviewed)
      try checkOriginal()
      let valid = try Self.decode(data)
      try ConnectionRecord(current: data).save(in: folder)
      defaults.set(data, forKey: "profiles")
      original = data
      record = ConnectionRecord(current: data)
      summaries = valid
      error = nil
    }
  }
}
