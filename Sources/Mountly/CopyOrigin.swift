import Foundation
import MountCore

/// The same profile UUID can outlive multiple mounts. A panel or a
/// filesystem lookup must finish against the bridge and session it started
/// with. Check busy state separately so queueing during another copy works.
@MainActor struct CopyOrigin {
  let mount: MountedOrigin
  var id: UUID { mount.id }
  let bridge: Bridge
  let generation: UInt64

  init(_ model: Manager, id: UUID) throws {
    let mount = try MountedOrigin(model, id: id)
    guard let bridge = mount.bridge, let generation = mount.generation else {
      throw Failure(L("Monte o volume primeiro."))
    }
    self.mount = mount
    self.bridge = bridge
    self.generation = generation
  }

  func requireMounted(_ model: Manager) throws {
    try mount.requireMounted(model)
  }

  func requireAvailable(
    _ model: Manager, working: String? = nil, control: DownloadControl? = nil
  ) throws {
    try requireMounted(model)
    try control?.checkCancelled()
    guard model.working[id] == working, model.copies[id]?.control === control,
      model.secondaryCopies[id] == nil, model.transfers[id] == nil, model.serverJobs[id] == nil
    else { throw Failure(L("Volume ocupado.")) }
  }

  func export(
    _ panel: any MountFilePanel, in model: Manager, edits: EditSession, phase: String,
    save: @MainActor (URL, LocalCopyFolder) async throws -> Void
  ) async throws {
    try requireAvailable(model)
    guard let url = try await model.chooseURL(panel, on: mount) else { return }
    try requireAvailable(model)
    model.working[id] = phase
    defer { if model.unconfirmed[id] == nil { model.working[id] = nil } }
    let folder = try await checkExport(model, file: url, edits: edits, phase: phase)
    try await save(url, folder)
  }

  func checkExport(
    _ model: Manager, file: URL, edits: EditSession, phase: String, freeName: Bool = true
  ) async throws -> LocalCopyFolder {
    try requireAvailable(model, working: phase)
    guard bridge.edits === edits else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
    let folder = try await model.validateCopyDestination(file, freeName: freeName)
    try requireAvailable(model, working: phase)
    guard bridge.edits === edits else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
    return folder
  }

  func approve(_ model: Manager, file: URL, freeName: Bool = false) async throws -> CopyApproval {
    try requireAvailable(model)
    let folder = try await model.validateCopyDestination(file, freeName: freeName)
    try requireAvailable(model)
    return CopyApproval(file, in: folder, from: bridge.storage, generation: generation)
  }
}

extension Manager {
  /// Do not put this lookup behind a slow recovery export. Consult live
  /// mount paths on return, including volumes attached during the lookup.
  @discardableResult
  func inspectCopyFolder(_ folder: URL, freeName: String? = nil) async throws -> LocalCopyFolder {
    try Task.checkCancellation()
    // Reject an obvious Mountly path before asking the mounted filesystem
    // for any attributes. Symlinks still need the real volume check below.
    let path = folder.path
    guard !mounts.values.contains(where: { path == $0.path || path.hasPrefix($0.path + "/") })
    else {
      throw Failure(L("Escolha uma pasta fora dos volumes do Mountly."))
    }
    let selected = try await LocalCopyFolder.inspect(folder, freeName: freeName)
    try Task.checkCancellation()
    guard !mounts.values.contains(where: { $0.path == selected.volumePath }) else {
      throw Failure(L("Escolha uma pasta fora dos volumes do Mountly."))
    }
    return selected
  }

  @discardableResult
  func validateCopyDestination(_ file: URL, freeName: Bool = false) async throws -> LocalCopyFolder
  {
    try await inspectCopyFolder(
      file.deletingLastPathComponent(), freeName: freeName ? file.lastPathComponent : nil)
  }
}
