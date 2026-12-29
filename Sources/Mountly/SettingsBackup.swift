import AppKit
import MountCore
import SwiftUI
import UniformTypeIdentifiers

struct BackupFile: Identifiable {
  let id = UUID()
  let archive: SettingsArchive
}

extension Manager {
  func archive(includeNetworks: Bool) throws -> SettingsArchive {
    try checkProfileList()
    let records = try profiles.map { summary in
      let profile = try account(for: summary).profile
      let paths = Self.defaults.stringArray(forKey: profile.favoritesKey) ?? []
      return SettingsArchive.Connection(profile, favorites: paths, includeNetworks: includeNetworks)
    }
    var settings = SettingsArchive.defaults
    for key in SettingsArchive.defaults.keys where Self.defaults.object(forKey: key) != nil {
      settings[key] = Self.defaults.integer(forKey: key)
    }
    return try SettingsArchive(connections: records, performance: settings)
  }

  func applyPerformance(_ archive: SettingsArchive) {
    for (key, value) in archive.performance where SettingsArchive.defaults[key] != nil {
      Self.defaults.set(value, forKey: key)
    }
    configureCache(Self.defaults.integer(forKey: "diskMiB"))
  }
}

extension Preferences {
  func exportBackup() {
    let save = NSSavePanel()
    save.nameFieldStringValue = "Mountly-backup.json"
    save.allowedContentTypes = [.json]
    save.message = L(
      "Inclui perfis, endereços, pastas favoritas e desempenho. O arquivo não é criptografado. Senhas e chaves ficam de fora."
    )
    let wifi = NSButton(
      checkboxWithTitle: L("Incluir nomes das redes Wi-Fi"), target: nil, action: nil)
    wifi.sizeToFit()
    save.accessoryView = wifi
    guard save.runModal() == .OK, let url = save.url else { return }
    do {
      let archive = try model.archive(includeNetworks: wifi.state == .on)
      try archive.save(url)
      backupMessage = L("Backup salvo e conferido.")
    } catch { backupMessage = error.localizedDescription }
  }
  func chooseBackup() {
    let open = NSOpenPanel()
    open.allowedContentTypes = [.json]
    open.allowsMultipleSelection = false
    guard open.runModal() == .OK, let url = open.url else { return }
    do {
      backup = BackupFile(archive: try SettingsArchive.open(url))
      backupMessage = ""
    } catch { backupMessage = error.localizedDescription }
  }
}

struct BackupReview: View {
  @ObservedObject var model: Manager
  let archive: SettingsArchive
  @Environment(\.dismiss) private var dismiss
  private struct Draft {
    let index: Int
    let account: Account
  }
  @State private var draft: Draft?
  @State private var saved = Set<Int>()
  @State private var error: String?
  @State private var applied = false
  @State private var page = 0

  var body: some View {
    if let draft {
      Editor(
        model: model, account: draft.account,
        close: {
          if model.profiles.contains(where: { $0.id == draft.account.profile.id }) {
            saved.insert(draft.index)
          }
          self.draft = nil
        }, restoring: archive.connections[draft.index]
      ).frame(width: 420).id(draft.index)
    } else {
      VStack(alignment: .leading, spacing: 12) {
        Text(L("Revisar backup")).font(.headline)
        Text(
          L(
            "Confira os endereços antes de informar credenciais. Cada conexão será criada com outro identificador, sem montagem automática e inicialmente em somente leitura."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
        Divider()
        if archive.connections.isEmpty { Text(L("Nenhum item encontrado.")) }
        ForEach(archive.connections.indices.dropFirst(page * 3).prefix(3), id: \.self) { index in
          let item = archive.connections[index]
          let duplicate = model.profiles.contains {
            $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame
          }
          HStack {
            VStack(alignment: .leading, spacing: 3) {
              Text(item.name).lineLimit(1).fontWeight(.medium)
              if !item.location.isEmpty {
                Text(item.location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  .truncationMode(.middle).help(item.location)
              }
              Text(item.kind.label + " · " + L("Favoritos") + " " + String(item.favorites.count))
                .font(.caption)
              if item.automatic {
                Text(
                  L("Regra anterior") + " · "
                    + [
                      item.networkRule?.title,
                      item.wifi ?? (item.restricted ? L("Rede Wi-Fi omitida") : nil),
                      item.networkRule == nil && !item.restricted
                        ? L("Montar automaticamente") : nil,
                    ]
                    .compactMap { $0 }.joined(separator: " · ")
                ).font(
                  .caption
                ).lineLimit(1)
              }
              if duplicate && !saved.contains(index) {
                Text(L("Nome em uso. Escolha outro ao configurar.")).font(.caption).foregroundStyle(
                  .orange)
              }
            }
            Spacer()
            if saved.contains(index) {
              Image(systemName: "checkmark.circle.fill").foregroundStyle(.teal)
            } else {
              Button(L("Configurar…")) {
                do { draft = Draft(index: index, account: try item.draft()) } catch {
                  self.error = error.localizedDescription
                }
              }.buttonStyle(.bordered)
            }
          }
        }
        if archive.connections.count > 3 {
          HStack {
            Button(L("Anterior")) { page -= 1 }.disabled(page == 0)
            Spacer()
            Text("\(page + 1) / \((archive.connections.count + 2) / 3)").font(.caption)
            Spacer()
            Button(L("Próxima")) { page += 1 }.disabled((page + 1) * 3 >= archive.connections.count)
          }.controlSize(.small)
        }
        Divider()
        if let error { Text(error).foregroundStyle(.orange) }
        let perf = archive.performance
        let disk = perf["diskMiB", default: 0]
        let days = perf["cacheDays", default: 0]
        let rate = perf["rate", default: 0]
        VStack(alignment: .leading, spacing: 4) {
          Text(L("Desempenho")).font(.headline)
          LabeledContent(
            L("Sessão e pastas"), value: "\(perf["idle",default:0]) s / \(perf["ttl",default:0]) s")
          let ahead = perf["cache", default: 512]
          LabeledContent(L("Leitura antecipada"), value: ahead == 0 ? L("Adaptativa") : "\(ahead) KiB")
          LabeledContent(L("Banda"), value: rate == 0 ? L("Sem limite") : "\(rate) KiB/s")
          LabeledContent(L("Cache no SSD"), value: disk == 0 ? L("Desativado") : "\(disk) MiB")
          if disk > 0 {
            LabeledContent(L("Espaço livre mínimo"), value: "\(perf["reserveGiB",default:0]) GiB")
            LabeledContent(
              L("Validade dos blocos"), value: days == 0 ? L("Sem limite") : "\(days) d")
            Text(L("Blocos versionados de S3 e WebDAV ficam no Mac sem criptografia adicional."))
              .foregroundStyle(.orange)
          }
        }.font(.caption)
        HStack {
          Button(applied ? L("Ajustes aplicados") : L("Aplicar desempenho")) {
            model.applyPerformance(archive)
            applied = true
          }.disabled(applied || model.busy)
          Spacer()
          Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
      }.padding(20).frame(width: 465)
    }
  }
}
