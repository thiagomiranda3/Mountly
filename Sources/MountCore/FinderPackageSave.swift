import Foundation
import Synchronization

/// One new, flat RTFD package in a scratch directory created by this
/// mounted Mac. Every member remains exportable until a single directory
/// rename and the final inventory have both been checked.
final class FinderPackageSave: Sendable {
  let source: String
  let target: String
  let session: UInt64
  static let limit = 64

  struct Member: Sendable {
    let path: String
    let entry: Entry
    let digest: Data
    let journal: Journal
  }

  private struct State {
    var created = false
    var invalid = false
    var sealed = false
    var lastActivity = ContinuousClock.now
    var timeout: Task<Void, Never>?

    mutating func finish() {
      timeout?.cancel()
      timeout = nil
      members = [:]
      writing = []
      backups = []
    }
    var members = [String: Member]()
    var writing = Set<String>()
    var backups = Set<String>()
  }
  private let state = Mutex(State())

  init?(_ source: String, session: UInt64) {
    guard let name = source.remoteName, !name.hasPrefix("."),
      name.lowercased().hasSuffix(".rtfd"), let parentName = parent(source).remoteName,
      FinderSaveFolder.recognizes(parentName),
      let target = FinderDocumentSave.destination(source)
    else { return nil }
    self.source = source
    self.target = target
    self.session = session
  }

  /// Used only to validate the intended name recorded for a local export.
  /// It confers no permission to upload, move or delete the child.
  static func proposedMember(_ path: String) -> String? {
    guard let name = path.remoteName, let package = parent(path).remoteName,
      package.lowercased().hasSuffix(".rtfd"),
      let wrapper = parent(parent(path)).remoteName, FinderSaveFolder.recognizes(wrapper),
      let target = FinderDocumentSave.destination(parent(path))
    else { return nil }
    return target.appendingRemote(name)
  }

  func created() { state.withLock { $0.created = true } }

  func invalidate() {
    state.withLock {
      $0.invalid = true
      $0.finish()
    }
  }

  // A process can disappear between the last UNLOCK and MOVE. Release
  // writer leases without removing the sealed exports. One cancellable
  // wait per in-flight package, none while the mount is idle.
  private func idleDeadline() -> Task<Void, Never> {
    Task { [weak self] in
      var delay: Duration = .seconds(60)
      while !Task.isCancelled {
        do { try await Task.sleep(for: delay) } catch { return }
        guard let next = self?.expireIfIdle() else { return }
        delay = next
      }
    }
  }

  @discardableResult
  func expireIfIdle(now: ContinuousClock.Instant = .now) -> Duration? {
    state.withLock { current in
      if current.invalid || current.sealed { return nil }
      if !current.writing.isEmpty { return .seconds(60) }
      let remaining = current.lastActivity + .seconds(60) - now
      if remaining > .zero { return remaining }
      current.invalid = true
      current.finish()
      return nil
    }
  }

  func begin(_ path: String, creating: Bool, replacing old: FinderLocks.File?) throws {
    guard let name = path.remoteName, parent(path).utf8.elementsEqual(source.utf8),
      !name.hasPrefix(FinderReservations.prefix), !name.hasPrefix("._"),
      name != ".DS_Store", !name.contains(".sb-")
    else { throw FinderDocumentSave.packageRefused }
    try state.withLock { current in
      guard current.created, !current.invalid, !current.sealed,
        !current.writing.contains(name)
      else { throw FinderVersions.documentChanged }
      if creating {
        guard old == nil, current.members[name] == nil,
          current.writing.count + current.members.count < Self.limit
        else { throw FinderVersions.documentChanged }
      } else {
        guard let old, old.session == session, old.origin == .created, !old.transient,
          old.path.utf8.elementsEqual(path.utf8), let prior = current.members[name],
          prior.path.utf8.elementsEqual(path.utf8), prior.entry.size == 0,
          prior.entry == old.entry, prior.digest == old.digest
        else { throw FinderVersions.documentChanged }
      }
      current.writing.insert(name)
    }
  }

  /// The previous name must be the empty file we just created, never a
  /// pre-existing member. Only journal-issued reservations may travel with it.
  func displaced(_ path: String, backup: String, old: Entry, digest: Data?) throws {
    guard let name = path.remoteName, let hidden = backup.remoteName,
      hidden.hasPrefix(FinderReservations.prefix), old.size == 0,
      parent(backup).utf8.elementsEqual(source.utf8)
    else { throw FinderVersions.documentChanged }
    try state.withLock { current in
      guard !current.invalid, !current.sealed, current.writing.contains(name),
        let receipt = current.members[name], receipt.entry == old, receipt.digest == digest,
        current.backups.count < Self.limit, current.backups.insert(hidden).inserted
      else { throw FinderVersions.documentChanged }
    }
  }

  func accepted(_ member: Member) throws {
    let name = member.entry.name
    guard member.path.remoteName?.utf8.elementsEqual(name.utf8) == true,
      !member.entry.directory, member.digest.count == 32
    else { throw FinderVersions.documentChanged }
    let old = try state.withLock { current in
      guard !current.invalid, !current.sealed, current.writing.remove(name) != nil
      else { throw FinderVersions.documentChanged }
      current.lastActivity = .now
      if current.timeout == nil { current.timeout = idleDeadline() }
      return current.members.updateValue(member, forKey: name)
    }
    // Only an initial zero can be superseded, after sealing its replacement.
    try old?.journal.confirmed()
  }

  func seal() throws -> Publication {
    try state.withLock { current in
      guard current.created, !current.invalid, !current.sealed, current.writing.isEmpty,
        let main = current.members["TXT.rtf"], main.entry.size > 0
      else { throw FinderVersions.documentChanged }
      current.sealed = true
      defer { current.finish() }
      return Publication(
        source: source, target: target, session: session,
        members: current.members, backups: current.backups)
    }
  }

  struct Publication: Sendable {
    let source: String
    let target: String
    let session: UInt64
    let members: [String: Member]
    let backups: Set<String>

    func require(_ path: String, at destination: String, generation: UInt64, on remote: Remote)
      throws
    {
      guard session == generation, source.utf8.elementsEqual(path.utf8),
        target.utf8.elementsEqual(destination.utf8),
        remote.p.kind.usesRename || remote.p.kind == .dav
      else { throw FinderVersions.documentChanged }
      var records = [PendingUpload]()
      for (name, file) in members {
        let record = try PendingUpload(folder: file.journal.folder)
        guard file.journal.destination == remote.p.recoveryTarget(file.path),
          record.path.utf8.elementsEqual(source.appendingRemote(name).utf8),
          record.documentDestination?.utf8.elementsEqual(target.appendingRemote(name).utf8) == true,
          record.sealedUpload == file.digest
        else { throw FinderVersions.documentChanged }
        try file.journal.files.requireVerified(file.journal.file, digest: file.digest)
        try file.journal.files.requireOriginal("journal.sqlite")
        try file.journal.files.requireOriginal("payload.plist")
        records.append(record)
      }
      guard let text = members["TXT.rtf"] else { throw FinderVersions.documentChanged }
      try text.journal.recordPackage(FinderPackageReceipt(members: records))
    }

    /// List independently of Finder's presentation filter. The server
    /// could retain the same file size and date after another writer's edit.
    func verify(_ directory: String, on remote: Remote, check: () throws -> Void) throws {
      try check()
      let entries = try remote.list(directory)
      guard entries.count == members.count + backups.count else {
        throw FinderVersions.documentChanged
      }
      var seen = [String: Entry]()
      for entry in entries {
        try check()
        guard !entry.directory, seen.updateValue(entry, forKey: entry.name) == nil else {
          throw FinderVersions.documentChanged
        }
        if backups.contains(entry.name), entry.size == 0 { continue }
        guard let receipt = members[entry.name],
          receipt.entry.name.utf8.elementsEqual(entry.name.utf8),
          receipt.entry.size == entry.size,
          try remote.publicationDigest(
            directory.appendingRemote(entry.name), entry: entry, check: check) == receipt.digest
        else { throw FinderVersions.documentChanged }
      }
      try check()
      #if DEBUG
        if directory.utf8.elementsEqual(target.utf8) {
          remote.onWriteStage?("packageReadBack")
        }
      #endif
      // A large attachment can take minutes to read. Re-list after the
      // last digest to detect additions or a changed earlier entry.
      for current in try remote.list(directory) {
        guard seen.removeValue(forKey: current.name) == current else {
          throw FinderVersions.documentChanged
        }
      }
      guard seen.isEmpty else { throw FinderVersions.documentChanged }
      try check()
    }

    func confirmed() throws {
      for member in members.values { try member.journal.confirmed() }
    }
  }
}
