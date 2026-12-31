import FSKit
import FinderSync
import MountCore
import ServiceManagement
import SwiftUI
import UserNotifications

struct Preferences: View {
  @ObservedObject var model: Manager
  var showFinderSettings = FinderIndicators.available
  @AppStorage("notifications") var notifications = false
  @AppStorage("idle") var idle = 30
  @AppStorage("ttl") var ttl = 15
  @AppStorage("rate") var rate = 0
  @AppStorage("diskMiB") var diskMiB = 0
  @AppStorage("reserveGiB") var reserveGiB = 1
  @AppStorage("cacheDays") var cacheDays = 0
  @AppStorage("cache") var cache = 0
  @AppStorage("fskit") var fskit = true
  @State var login = SMAppService.mainApp.status == .enabled
  @State var message = ""
  @State private var connectionsVisible = false
  @State private var finderEnabled = false
  @State var tab = 0
  @State var backupMessage = ""
  @State var backup: BackupFile?
  @State var backupJob: Task<Void, Never>?
  @State private var showCacheFolder = false
  @State private var showReceiptArchive = false
  @State private var showVault = false
  @State private var clearing = false
  var body: some View {
    VStack(spacing: 0) {
      Picker(L("Seção"), selection: $tab) {
        Text(L("Geral")).tag(0)
        Text(L("Desempenho")).tag(1)
        Text(L("Avançado")).tag(2)
      }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 24).padding(.top)
      switch tab {
      case 0:
        Form {
          Section(L("Inicialização")) {
            Toggle(
              L("Abrir ao iniciar sessão"),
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
              L("Notificar falhas de montagem e envio"),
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
            Button(L("Mostrar conexões…")) { connectionsVisible = true }
            if showFinderSettings {
              LabeledContent(L("Indicadores no Finder")) {
                Text(finderEnabled ? L("Ativados") : L("Desativados"))
                  .foregroundStyle(.secondary)
                Button(L("Gerenciar…")) {
                  FIFinderSyncController.showExtensionManagementInterface()
                }
              }
              .onAppear { finderEnabled = FinderIndicators.available && FIFinderSyncController.isExtensionEnabled }
              .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                finderEnabled = FinderIndicators.available && FIFinderSyncController.isExtensionEnabled
              }
              .help(L("Veja o estado dos arquivos também em Serviços → Ações do Mountly…"))
            }
            if Manager.signedExtension {
              Toggle(L("Preferir FSKit para leitura compatível"), isOn: $fskit)
              Button(L("Extensões do sistema…")) {
                _ = FSClient.shared.openFileSystemExtensionsSettings()
              }
            }
            Text(
              L(
                "Os volumes em modo de compatibilidade usam o cliente WebDAV do macOS em ~/Volumes. A ejeção preserva a configuração."
              )
            ).foregroundStyle(.secondary)
          }
          if !message.isEmpty { Text(message) }
        }
      case 1:
        Form {
          Section(L("Rede")) {
            Stepper(
              String(format: L("Encerrar sessões ociosas após %d s"), idle), value: $idle,
              in: 5...600, step: 5)
            Picker(L("Limite por conexão"), selection: $rate) {
              Text(L("Sem limite")).tag(0)
              ForEach([1, 5, 10, 25, 50], id: \.self) { Text("\($0) MiB/s").tag($0 * 1024) }
            }
          }
          Section("Cache") {
            Picker(L("Cache no SSD"), selection: $diskMiB) {
              Text(L("Desativado")).tag(0)
              ForEach([128, 512, 1024, 4096, 8192], id: \.self) { Text("\($0) MiB").tag($0) }
            }.onChange(of: diskMiB) { _, value in model.configureCache(value) }
            LabeledContent(L("Local do cache")) {
              Text(model.cacheFolder.label).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary)
              Button(L("Alterar…")) { showCacheFolder = true }
            }
            if diskMiB > 0 {
              Picker(L("Espaço livre mínimo"), selection: $reserveGiB) {
                ForEach([1, 2, 5, 10, 20, 50], id: \.self) { Text("\($0) GiB").tag($0) }
              }.onChange(of: reserveGiB) { _, value in
                model.configureCache(diskMiB, reserveGiB: value)
              }
              Picker(L("Validade dos blocos"), selection: $cacheDays) {
                Text(L("Sem limite")).tag(0)
                ForEach([1, 7, 30], id: \.self) { days in
                  Text(Duration.seconds(days * 86400).formatted(.units(allowed: [.days]))).tag(days)
                }
              }.onChange(of: cacheDays) { _, value in model.configureCache(diskMiB, days: value) }
            }
            Text(L("O cache guarda blocos de S3 e WebDAV sem criptografia adicional."))
              .font(
                .caption
              ).foregroundStyle(.secondary)
            Stepper(
              String(format: L("Revalidar pastas após %d s"), ttl), value: $ttl, in: 5...300,
              step: 5)
            Picker(L("Leitura antecipada"), selection: $cache) {
              Text(L("Adaptativa")).tag(0)
              ForEach([64, 256, 512, 1024, 2048, 4096], id: \.self) { Text("\($0) KiB").tag($0) }
            }
          }
          Text(L("Alterações aplicadas na próxima montagem em modo de compatibilidade."))
            .foregroundStyle(.secondary)
        }
      default:
        Form {
          Versions(model: model, updates: model.updates)
          Section(L("Backup de configurações")) {
            HStack {
              Button(L("Exportar backup…"), action: exportBackup)
              Button(L("Restaurar backup…"), action: chooseBackup)
            }.disabled(backupJob != nil)
            if let backupJob {
              HStack {
                ProgressView().controlSize(.small)
                Button(L("Cancelar")) { backupJob.cancel() }
              }
            }
            if !backupMessage.isEmpty { Text(backupMessage).font(.caption) }
          }
          Section(L("Dados locais")) {
            Button(L("Cofre local…")) { showVault = true }
              .disabled(model.vaultOperation != nil)
            Button(L("Registros neste Mac…")) { showReceiptArchive = true }
            Button(L("Limpar cache de leitura")) {
              clearing = true
              model.clear()
              Task {
                let cleared = await model.clearDiskCache()
                clearing = false
                message =
                  cleared
                  ? L("Cache dos volumes compatíveis liberado.")
                  : L("Cache indisponível. Confira o disco e tente novamente.")
              }
            }
            .disabled(clearing)
            if !message.isEmpty { Text(message).font(.caption) }
            Text(L("Os arquivos pendentes permanecem no Mac.")).foregroundStyle(.secondary)
          }
          Section(L("Diagnóstico")) {
            LabeledContent(L("Volumes montados"), value: String(model.mounts.count))
            LabeledContent(
              L("Extensão FSKit"),
              value: Manager.signedExtension ? L("Incluída") : L("Compilação local"))
            Button(L("Copiar diagnóstico sem nomes nem endereços")) {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(
                "Mountly \(Versions.label)\n\(ProcessInfo.processInfo.operatingSystemVersionString)\nMounted: \(model.mounts.count)\nPending: \(model.pending.values.reduce(0,+))",
                forType: .string)
            }
            Link(
              L("Mountly no GitHub · MIT"),
              destination: URL(string: "https://github.com/thiagomiranda3/Mountly")!)
          }
        }
      }
    }.formStyle(.grouped).frame(width: 490, height: 420)
      .sheet(isPresented: $connectionsVisible) {
        Panel(model: model, closePanel: { connectionsVisible = false })
      }
      .sheet(isPresented: $showCacheFolder) {
        CacheSettings(model: model, diskMiB: diskMiB)
      }
      .sheet(isPresented: $showVault) { LocalVaultPane(model: model).presentationSizing(.fitted) }
      .sheet(isPresented: $showReceiptArchive) {
        ReceiptArchiveView(profiles: model.profiles, mounts: { Array(model.mounts.values) })
          .presentationSizing(.fitted)
      }
      .sheet(item: $backup) { file in BackupReview(model: model, archive: file.archive) }
  }
}
