import FSKit
import MountCore
import ServiceManagement
import SwiftUI
import UserNotifications

struct Preferences: View {
  @ObservedObject var model: Manager
  @AppStorage("notifications") var notifications = false
  @AppStorage("idle") var idle = 30
  @AppStorage("ttl") var ttl = 15
  @AppStorage("rate") var rate = 0
  @AppStorage("diskMiB") var diskMiB = 0
  @AppStorage("cache") var cache = 512
  @AppStorage("fskit") var fskit = true
  @State var login = SMAppService.mainApp.status == .enabled
  @State var message = ""
  @State var tab = 0
  var body: some View {
    VStack(spacing: 0) {
      Picker("Seção", selection: $tab) {
        Text("Geral").tag(0)
        Text("Desempenho").tag(1)
        Text("Avançado").tag(2)
      }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 24).padding(.top)
      switch tab {
      case 0:
        Form {
          Section("Inicialização") {
            Toggle(
              "Abrir ao iniciar sessão",
              isOn: Binding(
                get: { login },
                set: { state in
                  do {
                    if state {
                      try SMAppService.mainApp.register()
                    } else {
                      try SMAppService.mainApp.unregister()
                    }
                    login = SMAppService.mainApp.status == .enabled
                    if state && !login { SMAppService.openSystemSettingsLoginItems() }
                  } catch { message = error.localizedDescription }
                }))
            Toggle(
              "Notificar falhas de montagem e envio",
              isOn: Binding(
                get: { notifications },
                set: { state in
                  if state {
                    Task {
                      notifications =
                        (try? await UNUserNotificationCenter.current().requestAuthorization(
                          options: [.alert])) == true
                    }
                  } else {
                    notifications = false
                  }
                }))
          }
          Section("Finder") {
            if Manager.signedExtension {
              Toggle("Preferir FSKit para leitura compatível", isOn: $fskit)
              Button("Extensões do sistema…") {
                _ = FSClient.shared.openFileSystemExtensionsSettings()
              }
            }
            Text(
              "Os volumes em modo de compatibilidade usam o cliente WebDAV do macOS em ~/Volumes. A ejeção preserva a configuração."
            ).foregroundStyle(.secondary)
          }
          if !message.isEmpty { Text(message) }
        }
      case 1:
        Form {
          Section("Rede") {
            Stepper("Encerrar sessões ociosas após \(idle) s", value: $idle, in: 5...600, step: 5)
            Picker("Limite por conexão", selection: $rate) {
              Text("Sem limite").tag(0)
              ForEach([1, 5, 10, 25, 50], id: \.self) { Text("\($0) MiB/s").tag($0 * 1024) }
            }
          }
          Section("Cache") {
            Picker("Cache no SSD", selection: $diskMiB) {
              Text("Desativado").tag(0)
              ForEach([128, 512, 1024, 4096, 8192], id: \.self) { Text("\($0) MiB").tag($0) }
            }.onChange(of: diskMiB) { _, value in model.configureCache(value) }
            Text("Blocos versionados de S3 e WebDAV ficam no Mac sem criptografia adicional.").font(
              .caption
            ).foregroundStyle(.secondary)
            Stepper("Revalidar pastas após \(ttl) s", value: $ttl, in: 5...300, step: 5)
            Picker("Leitura antecipada", selection: $cache) {
              ForEach([64, 256, 512, 1024, 2048, 4096], id: \.self) { Text("\($0) KiB").tag($0) }
            }
          }
          Text("Alterações aplicadas na próxima montagem em modo de compatibilidade.")
            .foregroundStyle(.secondary)
        }
      default:
        Form {
          Section("Dados locais") {
            Button("Limpar cache de leitura") {
              model.clear()
              Task {
                await Task.detached { BlockCache.shared.purge() }.value
                message = "Cache dos volumes compatíveis liberado."
              }
            }
            Text("Os arquivos pendentes permanecem no Mac.").foregroundStyle(.secondary)
          }
          Section("Diagnóstico") {
            LabeledContent("Volumes montados", value: String(model.mounts.count))
            LabeledContent(
              "Extensão FSKit", value: Manager.signedExtension ? "Incluída" : "Compilação local")
            Button("Copiar diagnóstico sem nomes nem endereços") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(
                "Mountly \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")\n\(ProcessInfo.processInfo.operatingSystemVersionString)\nMounted: \(model.mounts.count)\nPending: \(model.pending.values.reduce(0,+))",
                forType: .string)
            }
            Link(
              "Mountly no GitHub · MIT",
              destination: URL(string: "https://github.com/thiagomiranda3/Mountly")!)
          }
          if !message.isEmpty { Text(message) }
        }
      }
    }.formStyle(.grouped).frame(width: 490, height: 420)
  }
}
