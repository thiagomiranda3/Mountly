import AppKit
import Combine
import MountCore
import SwiftUI

/// This choice is local to the Mac. A damaged preference must never
/// silently send new blocks to the internal drive.
enum CacheFolder: Equatable, Sendable {
  case standard
  case custom(CacheLocation)
  case unavailable

  static let key = "readCacheFolder"
  @MainActor static func read() -> Self {
    guard let saved = Manager.defaults.object(forKey: key) else { return .standard }
    guard let data = saved as? Data,
      let location = try? PropertyListDecoder().decode(CacheLocation.self, from: data)
    else { return .unavailable }
    return .custom(location)
  }
  var location: CacheLocation? {
    if case .custom(let location) = self { return location }
    return nil
  }
  var label: String {
    switch self {
    case .standard: L("Padrão do Mac")
    case .custom(let location): location.directory.deletingLastPathComponent().lastPathComponent
    case .unavailable: L("Indisponível")
    }
  }
}

struct CacheSettings: View {
  @ObservedObject var model: Manager
  let diskMiB: Int
  @Environment(\.dismiss) private var dismiss
  @State var pending: CacheLocation.Review?
  @State var available: Bool?
  @State private var working = false
  @State private var issue = ""
  @State private var volumeChange = 0
  private var events: AnyPublisher<Notification, Never> {
    let center = NSWorkspace.shared.notificationCenter
    return center.publisher(for: NSWorkspace.didMountNotification)
      .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
      .eraseToAnyPublisher()
  }

  private func choose() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.resolvesAliases = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L("Revisar")
    panel.message = L("Escolha onde criar uma pasta exclusiva para o cache de leitura.")
    guard panel.runModal() == .OK, let parent = panel.url else { return }
    issue = ""
    working = true
    Task {
      defer { working = false }
      do { pending = try await Task.detached { try CacheLocation.Review(parent) }.value } catch {
        issue = error.localizedDescription
      }
    }
  }

  private func apply(_ review: CacheLocation.Review?) {
    issue = ""
    working = true
    Task {
      defer { working = false }
      do {
        if let review { try review.exclude(Array(model.mounts.values)) }
        let location = try await Task.detached { try review?.create() }.value
        try model.selectCacheFolder(location, mib: diskMiB)
        dismiss()
      } catch {
        pending = nil
        issue = error.localizedDescription
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label(L("Local do cache"), systemImage: "externaldrive").font(.headline)
      VStack(alignment: .leading, spacing: 7) {
        Text(pending != nil ? L("Pasta escolhida") : L("Local atual")).font(.caption)
          .foregroundStyle(.secondary)
        if let url = pending?.parent ?? model.cacheFolder.location?.directory {
          Text(url.path).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
            .help(url.path)
        } else {
          Text(model.cacheFolder.label)
        }
        if pending == nil && (model.cacheFolder == .unavailable || available == false) {
          Label(
            L("Cache suspenso. As leituras continuam pela rede."),
            systemImage: "exclamationmark.triangle"
          ).foregroundStyle(.orange)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).padding(12)
      .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))

      if pending != nil {
        Text(
          L(
            "O Mountly criará uma subpasta neste disco para os blocos de leitura. Use apenas discos de confiança."
          ))
      } else {
        Text(
          L(
            "Se o disco for ejetado, o cache volta a funcionar quando a pasta original estiver disponível no mesmo caminho."
          ))
      }
      Text(
        L(
          "Trocar o local mantém o cache anterior onde está. As edições pendentes continuam no Mac."
        )
      )
      .font(.callout).foregroundStyle(.secondary)
      if !issue.isEmpty { Text(issue).font(.callout).foregroundStyle(.red) }
      HStack {
        if let pending {
          Button(L("Voltar")) { self.pending = nil }.keyboardShortcut(.cancelAction)
          Spacer()
          Button(L("Criar e usar")) { apply(pending) }.keyboardShortcut(.defaultAction)
        } else {
          if model.cacheFolder != .standard {
            Button(L("Usar padrão")) { apply(nil) }
          }
          Spacer()
          Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
          Button(L("Escolher pasta…"), action: choose).keyboardShortcut(.defaultAction)
        }
      }.disabled(working)
    }
    .padding(20).frame(width: 425)
    .interactiveDismissDisabled(working)
    .onReceive(events) { _ in volumeChange &+= 1 }
    .onChange(of: model.cacheFolder) { volumeChange &+= 1 }
    .task(id: volumeChange) {
      if let location = model.cacheFolder.location {
        let accessible = await Task.detached { location.available }.value
        if !Task.isCancelled { available = accessible }
      }
    }
  }
}
