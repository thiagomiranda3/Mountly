import Foundation
import MountCore

/// The same profile UUID can outlive multiple mounts. A panel or a
/// filesystem lookup must finish against the bridge and session it started
/// with. Check busy state separately so queueing during another copy works.
@MainActor struct CopyOrigin {
  let id: UUID
  let bridge: Bridge
  let generation: UInt64
  private let point: URL

  init(_ model: Manager, id: UUID) throws {
    guard let bridge = model.bridges[id], let point = model.mounts[id] else {
      throw Failure(L("Monte o volume primeiro."))
    }
    self.id = id
    self.bridge = bridge
    self.point = point
    generation = bridge.storage.sessionGeneration
  }

  func requireMounted(_ model: Manager) throws {
    try Task.checkCancellation()
    guard model.bridges[id] === bridge, model.mounts[id] == point,
      bridge.storage.sessionGeneration == generation
    else {
      throw Failure(L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo."), 412)
    }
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

  func checkExport(
    _ model: Manager, file: URL, edits: EditSession, phase: String
  ) async throws {
    try requireAvailable(model, working: phase)
    guard bridge.edits === edits else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
    try await model.validateCopyDestination(file)
    try requireAvailable(model, working: phase)
    guard bridge.edits === edits else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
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
