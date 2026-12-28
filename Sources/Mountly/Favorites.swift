import MountCore
import SwiftUI

extension Manager {
  func favorites(_ id: UUID) -> [String] {
    guard let key = favoriteKeys[id] else { return [] }
    return Self.defaults.stringArray(forKey: key) ?? []
  }

  func pin(_ id: UUID, path: String, enabled: Bool) {
    guard mounts[id] != nil, let key = favoriteKeys[id], !path.isEmpty,
      let components = try? pathParts(path), components.joined(separator: "/") == path
    else { return }
    var list = favorites(id)
    list.removeAll { $0 == path }
    if enabled { list.insert(path, at: 0) }
    Self.defaults.set(list, forKey: key)
    objectWillChange.send()
  }

  func chooseFavorite(_ id: UUID) {
    guard let root = mounts[id], let key = favoriteKeys[id] else { return }
    let panel = NSOpenPanel()
    panel.directoryURL = root
    panel.message = L("Escolha uma pasta neste volume.")
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url, mounts[id] == root,
      favoriteKeys[id] == key, working[id] == nil
    else { return }
    let prefix = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    guard parts.starts(with: prefix), parts.count > prefix.count else {
      alert = L("Escolha uma pasta neste volume.")
      return
    }
    let visible = parts.dropFirst(prefix.count).joined(separator: "/")
    let bridge = bridges[id]
    Task {
      do {
        _ = try await FavoriteFolders.resolve(visible, under: root)
        let path = try await bridge?.remotePath(visible) ?? visible
        guard mounts[id] == root, favoriteKeys[id] == key, bridges[id] === bridge else { return }
        pin(id, path: path, enabled: true)
      } catch { alert = error.localizedDescription }
    }
  }

  func openFavorite(_ id: UUID, path: String) {
    guard let root = mounts[id], let key = favoriteKeys[id], favorites(id).contains(path)
    else { return }
    let bridge = bridges[id]
    Task {
      do {
        let visible = try await bridge?.favoritePath(path) ?? path
        let folder = try await FavoriteFolders.resolve(visible, under: root)
        guard mounts[id] == root, favoriteKeys[id] == key, bridges[id] === bridge else { return }
        if NSWorkspace.shared.open(folder) { return }
      } catch {}
      alert = L("A pasta favorita mudou ou está indisponível.") + " " + path
    }
  }
}

struct FavoritesMenu: View {
  @ObservedObject var model: Manager
  let id: UUID
  var body: some View {
    let paths = model.favorites(id)
    Menu {
      Button(L("Adicionar pasta favorita…")) { model.chooseFavorite(id) }
      if !paths.isEmpty {
        Divider()
        ForEach(paths, id: \.self) { path in
          Button(path) { model.openFavorite(id, path: path) }
        }
        Divider()
        Menu(L("Remover dos favoritos")) {
          ForEach(paths, id: \.self) { path in
            Button(path) { model.pin(id, path: path, enabled: false) }
          }
        }
      }
    } label: {
      Image(systemName: paths.isEmpty ? "star" : "star.fill")
        .frame(width: 24, height: 24).contentShape(Rectangle())
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel(L("Pastas favoritas")).help(L("Pastas favoritas"))
  }
}
