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
  func shortcutStatus(_ id: UUID) async -> String {
    if let state = working[id] { return state }
    let revision = profiles.first { $0.id == id }?.revision
    let pending = try? await Journal.inspectPending(id)
    if let state = working[id] { return state }
    guard let profile = profiles.first(where: { $0.id == id }), profile.revision == revision else {
      return L("Conexão indisponível. Abra o Mountly e escolha o volume novamente.")
    }
    guard let pending else { return L("Não foi possível ler a pasta de recuperação.") }
    if pending { return L("Há arquivos locais pendentes.") }
    if copies[id] != nil || secondaryCopies[id] != nil || transfers[id] != nil {
      return L("Transferência em andamento")
    }
    if issues[id] != nil { return L("Verifique o volume no Mountly.") }
    return mounts[id] != nil ? L("Montado") : L("Desmontado")
  }

  func shortcutEject(_ id: UUID) async throws {
    try await ejectChecked(id, confirm: nil)
    guard mounts[id] == nil else { throw Failure(issues[id] ?? L("Volume ocupado.")) }
  }

  func shortcutCopy(_ id: UUID, source: String, directory: URL) async throws -> URL {
    let parts = try pathParts(source)
    guard let name = parts.last, !name.hasPrefix("."), parts.joined(separator: "/") == source,
      let bridge = bridges[id], bridge.edits == nil, mounts[id] != nil
    else { throw Failure(L("Use um caminho relativo em um volume de leitura ou de rede montado.")) }
    let dest = directory.appendingPathComponent(name, isDirectory: false)
    let origin = try CopyOrigin(self, id: id)
    let approval = try await origin.approve(self, file: dest, freeName: true)
    let control = DownloadControl()
    copies[id] = CopyJob(id: id, path: source, control: control)
    let updates = copyUpdates(id, control: control)
    defer {
      updates.finish()
      if copies[id]?.control === control { copies[id] = nil }
    }
    let path = try await bridge.remotePath(source)
    try origin.requireAvailable(self, control: control)
    copies[id]?.indicatorPaths = [path]
    try await bridge.storage.download(
      path, to: dest, control: control, verifiedCopy: true, approval: approval,
      progress: updates.report)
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
    return .result(value: await model.shortcutStatus(item.id))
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
