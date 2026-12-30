import CryptoKit
import Foundation

// Keep the directory membership separate from the byte receipts.
// Only visited directories can appear here, never a local draft.
struct OfflineExportManifest: Sendable {
  struct Member: Sendable {
    let name: String
    let file: Int?
  }
  private let origin: Storage.Session
  let plan: FolderSnapshot
  private let groups: [String: [String: Member]]

  func check(_ listing: [Entry], in folder: String) throws {
    guard listing.count <= 200_000, let members = groups[folder] else {
      throw OfflineServerCopy.changed
    }
    try ExFAT.validate(listing, in: folder)
    var found = 0
    for entry in listing {
      try Task.checkCancellation()
      guard let member = members[TransferPreview.folded(entry.name)] else { continue }
      guard member.name.utf8.elementsEqual(entry.name.utf8) else {
        throw OfflineServerCopy.changed
      }
      if let index = member.file {
        guard entry == plan.files[index].entry else {
          throw OfflineServerCopy.changed(at: plan.files[index].relative)
        }
      } else if !entry.directory {
        throw OfflineServerCopy.changed
      }
      found += 1
    }
    guard found == members.count else { throw OfflineServerCopy.changed }
  }

  init(_ files: [OfflineServerCopy], from storage: Storage, to destination: URL? = nil) throws {
    guard !files.isEmpty, files.count <= 200_000, destination != nil || files.count == 1 else {
      throw OfflineVersionReport.tooLarge
    }
    origin = storage.currentSession
    var plan = FolderSnapshot()
    var groups = [String: [String: Member]]()
    var identity = SHA256()
    func bind(_ value: String) {
      identity.update(data: Data(value.utf8))
      identity.update(data: Data([0]))
    }
    bind("Mountly-offline-differences-1")
    bind(storage.profile.recoveryTarget(""))
    let target = destination?.standardizedFileURL.path ?? ""
    bind(target)
    let prefix = target.utf8.count
    for (index, file) in files.enumerated() {
      try Task.checkCancellation()
      try file.validate(storage)
      let path = file.path
      let parts = try pathParts(path)
      guard !parts.isEmpty, destination == nil || prefix + path.utf8.count < 900,
        parts.joined(separator: "/").utf8.elementsEqual(path.utf8),
        !file.entry.etag.utf8.contains(0)
      else { throw FolderCopy.conflict(path) }
      var parent = ""
      for (offset, name) in parts.enumerated() {
        let key = TransferPreview.folded(name)
        let isFile = offset == parts.count - 1
        let child = parent.appendingRemote(name)
        if let prior = groups[parent]?[key] {
          guard prior.file == nil, !isFile, prior.name.utf8.elementsEqual(name.utf8)
          else { throw FolderCopy.conflict(path) }
        } else {
          groups[parent, default: [:]][key] = .init(name: name, file: isFile ? index : nil)
          if !isFile {
            guard plan.directories.count <= 200_000 - files.count else {
              throw OfflineVersionReport.tooLarge
            }
            plan.directories.append(child)
          }
        }
        parent = child
      }
      guard file.size <= Int64.max - plan.bytes else { throw OfflineVersionReport.tooLarge }
      plan.bytes += file.size
      plan.files.append(.init(relative: path, entry: file.entry))
      bind(path)
      bind(String(file.entry.size))
      bind(file.entry.etag)
      bind(String(file.entry.modified.timeIntervalSinceReferenceDate.bitPattern))
      bind(file.reviewedDigest?.base64EncodedString() ?? "")
    }
    plan.identity = Data(identity.finalize())
    self.plan = plan
    self.groups = groups
  }

  /// Every reply belongs to the same uninterrupted selection. Even a
  /// pause that ended while waiting for the server retires that reply.
  @discardableResult
  func confirm(
    _ storage: Storage, control: DownloadControl,
    checkDestination: () throws -> Void = {}
  ) async throws -> UInt64 {
    while true {
      try await control.checkpoint()
      let sequence = control.pauseSequence
      try storage.checkSession(origin)
      try checkDestination()
      let reader = storage.offlineReader(session: origin.generation)
      do {
        for path in plan.directories {
          guard try control.ready(since: sequence) else { throw DownloadPaused() }
          let items = try await DownloadControl.interruptibleRead(control) {
            try await reader.list(path)
          }
          try check(items, in: path)
        }
        try storage.checkSession(origin)
        try checkDestination()
        if try control.ready(since: sequence) { return sequence }
      } catch is DownloadPaused {
        // Resume from a complete manifest. The earlier answers may be stale.
        continue
      }
    }
  }
}
