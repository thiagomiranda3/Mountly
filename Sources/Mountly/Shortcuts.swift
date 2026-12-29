import AppIntents
import Foundation
import MountCore

/// Resolve profile IDs again at invocation. Never put hostnames, remote
/// paths or authentication material into the Shortcuts profile picker.
struct VolumeEntity: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Volume do Mountly"
  static let defaultQuery = VolumeQuery()
  let id: UUID
  let name: String
  let kind: String
  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(name)", subtitle: "\(kind)")
  }

  init(_ item: Summary) {
    id = item.id
    name = item.name
    kind = item.kind.label
  }
  @MainActor func resolve() throws -> (Manager, Summary) {
    guard let manager = AppDelegate.manager,
      let profile = manager.profiles.first(where: { $0.id == id })
    else { throw Failure(L("Conexão indisponível. Abra o Mountly e escolha o volume novamente.")) }
    return (manager, profile)
  }
}

struct VolumeQuery: EntityQuery {
  @MainActor func suggestedEntities() async throws -> [VolumeEntity] {
    (AppDelegate.manager?.profiles ?? []).map(VolumeEntity.init)
  }
  func entities(for identifiers: [UUID]) async throws -> [VolumeEntity] {
    let all = try await suggestedEntities()
    return identifiers.compactMap { id in all.first { $0.id == id } }
  }
}

extension Manager {
  func shortcutStatus(_ id: UUID) -> String {
    if let state = working[id] { return state }
    guard let folders = try? Journal.pending(id) else {
      return L("Não foi possível ler a pasta de recuperação.")
    }
    if !folders.isEmpty { return L("Há arquivos locais pendentes.") }
    if copies[id] != nil || transfers[id] != nil { return L("Transferência em andamento") }
    if issues[id] != nil { return L("Verifique o volume no Mountly.") }
    return mounts[id] != nil ? L("Montado") : L("Desmontado")
  }

  func shortcutEject(_ id: UUID) async throws {
    guard working[id] == nil, transfers[id] == nil, copies[id] == nil else {
      throw Failure(L("Volume ocupado."))
    }
    guard mounts[id] != nil else { return }
    let drafts = bridges[id]?.edits?.drafts
    guard try Journal.pending(id).isEmpty, drafts?.needsReview != true,
      drafts?.paths.isEmpty != false
    else { throw Failure(L("Há arquivos locais pendentes.")) }
    if case .watching(let count) = automaticStatus[id], count > 0 {
      throw Failure(
        automatic[id]?.historyOnly == true
          ? L("Há versões aguardando cópia local.") : L("Há edições aguardando envio."))
    }
    await eject(id)
    guard mounts[id] == nil else { throw Failure(issues[id] ?? L("Volume ocupado.")) }
  }

  func shortcutCopy(_ id: UUID, source: String, directory: URL) async throws -> URL {
    let parts = try pathParts(source)
    guard let name = parts.last, !name.hasPrefix("."), parts.joined(separator: "/") == source,
      let bridge = bridges[id], bridge.edits == nil, mounts[id] != nil
    else { throw Failure(L("Use um caminho relativo em um volume de leitura ou de rede montado.")) }
    let dest = directory.appendingPathComponent(name, isDirectory: false)
    try validateCopyDestination(dest)
    guard copies[id] == nil, working[id] == nil else { throw Failure(L("Volume ocupado.")) }
    let control = DownloadControl()
    copies[id] = CopyJob(id: id, path: source, control: control)
    let updates = copyUpdates(id, control: control)
    defer {
      updates.finish()
      if copies[id]?.control === control { copies[id] = nil }
    }
    let path = try await bridge.remotePath(source)
    copies[id]?.indicatorPaths = [path]
    try await bridge.storage.download(
      path, to: dest, control: control, verifiedCopy: true, progress: updates.report)
    let receipt = bridge.storage.profile.kind == .crypt ? bridge.storage.profile.name : name
    remember(L("Cópia verificada e salva · ") + receipt)
    return dest
  }
}

struct MountVolumeIntent: AppIntent {
  static let title: LocalizedStringResource = "Montar volume do Mountly"
  @Parameter(title: "Volume") var volume: VolumeEntity
  @MainActor func perform() async throws -> some IntentResult {
    let (model, item) = try volume.resolve()
    try await model.mountFromShortcut(item)
    return .result()
  }
}

struct VolumeStatusIntent: AppIntent {
  static let title: LocalizedStringResource = "Consultar estado do volume do Mountly"
  @Parameter(title: "Volume") var volume: VolumeEntity
  @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
    let (model, item) = try volume.resolve()
    return .result(value: model.shortcutStatus(item.id))
  }
}

struct EjectVolumeIntent: AppIntent {
  static let title: LocalizedStringResource = "Ejetar volume do Mountly"
  @Parameter(title: "Volume") var volume: VolumeEntity
  @MainActor func perform() async throws -> some IntentResult {
    let (model, item) = try volume.resolve()
    try await model.shortcutEject(item.id)
    return .result()
  }
}

struct CopyVolumeFileIntent: AppIntent {
  static let title: LocalizedStringResource = "Salvar arquivo do Mountly em Downloads"
  @Parameter(title: "Volume") var volume: VolumeEntity
  @Parameter(title: "Caminho relativo do arquivo") var path: String
  @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
    let (model, item) = try volume.resolve()
    let url = try await model.shortcutCopy(item.id, source: path, directory: .downloadsDirectory)
    return .result(value: url.path)
  }
}
