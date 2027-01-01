import MountCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
  static weak var manager: Manager?
  func applicationDidFinishLaunching(_ notification: Notification) {
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") { return }
    #endif
    NSApp.servicesProvider = self
    if let model = Self.manager {
      model.updates.launch(model)
      Task {
        if await ShareVerification.recoverAbandoned() > 0 {
          model.alert = L("Uma montagem de conferência não pôde ser limpa. Confira os volumes de rede no Mac.")
        }
      }
    }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard let model = Self.manager else { return true }
    if let dialog = sender.modalWindow ?? model.settings?.attachedSheet {
      sender.activate(ignoringOtherApps: true)
      dialog.makeKeyAndOrderFront(nil)
    } else if let copy = model.copyWindows.frontmost(in: sender.orderedWindows) {
      copy.present()
    } else if let login = model.cloudWindow {
      login.present()
    } else {
      model.preferences()
    }
    return false
  }
  func applicationWillTerminate(_ notification: Notification) {
    guard let model = Self.manager else { return }
    model.updates.finish(model)
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let model = Self.manager else { return .terminateNow }
    if model.busy {
      model.alert = L("Aguarde a operação atual terminar.")
      return .terminateCancel
    }
    if model.mounts.isEmpty && !model.updates.staging { return .terminateNow }
    Task {
      if model.updates.staging { await model.updates.cancelStaging() }
      guard !model.busy else {
        sender.reply(toApplicationShouldTerminate: false)
        return
      }
      for id in Array(model.mounts.keys) { await model.eject(id) }
      sender.reply(toApplicationShouldTerminate: model.mounts.isEmpty && !model.busy)
    }
    return .terminateLater
  }
}

@main struct MountlyApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
  @StateObject var manager: Manager
  init() {
    let model = Manager()
    _manager = StateObject(wrappedValue: model)
    AppDelegate.manager = model
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") { Task { await smokeTest(model) } }
    #endif
  }
  var body: some Scene {
    MenuBarExtra {
      Panel(model: manager)
    } label: {
      let attention = manager.menuNeedsAttention
      Image(
        systemName: attention
          ? "externaldrive.badge.exclamationmark" : "externaldrive.connected.to.line.below"
      )
      .accessibilityLabel(attention ? L("Mountly, requer atenção") : "Mountly")
    }.menuBarExtraStyle(.window)
  }
}

struct Panel: View {
  @ObservedObject var model: Manager
  var closePanel: (() -> Void)? = nil
  @State private var editing: Account?
  @State private var exploring: Storage?
  @State private var activity = false
  @State private var selectedRead: UUID?
  @State private var selectedSave: UUID?
  private struct Detail {
    let summary: Summary
    var list: OfflineSelectionReference?
  }
  @State private var detail: Detail?
  @State private var storedOriginals: Summary?
  @State private var incoming: Summary?
  @State private var remount: Summary?
  private struct Opening: Identifiable {
    let id = UUID()
    let summary: Summary
    let browse: Bool
  }
  @State private var opening: Opening?
  var body: some View {
    Group {
      if let editing {
        Editor(model: model, account: editing, close: { self.editing = nil })
      } else if let exploring {
        RemoteExplorer(
          model: model, storage: exploring, choosingProfile: true, back: { self.exploring = nil }
        ) {
          path in
          let session = exploring.sessionGeneration
          let original = try await model.accountForUnmountedProfile(Summary(exploring.profile))
          guard self.exploring === exploring, session == exploring.sessionGeneration else {
            throw CancellationError()
          }
          var current = original.profile
          current.readOnly = true
          guard current == exploring.profile else { throw Failure(L("Destino modificado.")) }
          editing = try original.scoped(to: path)
          self.exploring = nil
        }
      } else if let disk = incoming, model.profiles.contains(disk) {
        OfflineInboxView(model: model, summary: disk) { incoming = nil }
      } else if let disk = storedOriginals, model.mounts[disk.id] == nil,
        model.profiles.contains(disk)
      {
        StoredOriginalsView(model: model, summary: disk) { storedOriginals = nil }
      } else if let detail, model.mounts[detail.summary.id] != nil {
        VolumeDetails(model: model, summary: detail.summary, list: detail.list) {
          self.detail = nil
        }
      } else if activity {
        transfers.onDisappear {
          selectedRead = nil
          selectedSave = nil
        }
      } else {
        home.task(id: opening?.id) { [opening] in
          if let opening { await open(opening) }
        }
        .onDisappear { opening = nil }
        .onChange(of: opening.flatMap { model.working[$0.summary.id] } != nil) { _, busy in
          if busy { opening = nil }
        }
      }
    }.frame(width: 368).fixedSize(horizontal: false, vertical: true)
      .onAppear { model.refreshPending() }
      .onChange(of: model.mounts) { _, values in
        if let detail, values[detail.summary.id] == nil { self.detail = nil }
        if let disk = storedOriginals, values[disk.id] != nil { storedOriginals = nil }
      }
      .onChange(of: model.profiles) { _, profiles in
        if let disk = incoming, !profiles.contains(disk) { incoming = nil }
        if let disk = storedOriginals, !profiles.contains(disk) { storedOriginals = nil }
      }
      .alert(
        L("Ejetar para editar?"),
        isPresented: Binding(get: { remount != nil }, set: { if !$0 { remount = nil } }),
        presenting: remount
      ) { p in
        Button(L("Cancelar"), role: .cancel) {}
        Button(L("Ejetar e editar")) {
          Task {
            await model.eject(p.id)
            if model.mounts[p.id] == nil { edit(p) }
          }
        }
      } message: { _ in
        Text(L("Feche os arquivos em uso. Depois de salvar, monte o volume novamente."))
      }
  }
  var home: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 9) {
        Image(systemName: "externaldrive.connected.to.line.below").font(.title2).foregroundStyle(
          .teal)
        Text("Mountly").font(.title3.bold())
        Spacer()
        icon("square.and.arrow.down", L("Importar modelo de conexão"), loadTemplate)
          .disabled(model.profileIssue != nil)
        let queued = model.copyQueue.waiting.count
        icon("arrow.up.arrow.down", L("Transferências")) { activity = true }
          .overlay(alignment: .topTrailing) {
            if queued > 0 {
              Text(String(queued)).font(.system(size: 9, weight: .semibold).monospacedDigit())
                .padding(.horizontal, 3).frame(minWidth: 14, minHeight: 14)
                .foregroundStyle(.white).background(Color.accentColor, in: Capsule())
                .offset(x: 7, y: -4).allowsHitTesting(false).accessibilityHidden(true)
            }
          }
          .accessibilityValue(queued == 0 ? "" : L("Na fila") + " " + String(queued))
        if let closePanel {
          icon("xmark.circle", L("Fechar"), closePanel)
        } else {
          icon("gearshape", L("Ajustes…")) { model.preferences() }
        }
      }.padding(16)
      Divider()
      if let problem = model.profileIssue {
        ProfileRecovery(model: model, problem: problem)
      }
      if model.profiles.isEmpty && model.profileIssue == nil {
        VStack(spacing: 9) {
          Image(systemName: "externaldrive.badge.plus").font(.system(size: 36, weight: .light))
            .foregroundStyle(.secondary)
          Text(L("Seu primeiro volume")).font(.headline)
          Text(L("Conecte um servidor ou bucket para abrir seus arquivos no Finder.")).font(
            .callout
          )
          .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(24)
      } else if !model.profiles.isEmpty {
        ScrollView {
          VStack(spacing: 2) {
            ForEach(model.profiles) { p in row(p) }
          }.padding(8)
        }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 380).fixedSize(
          horizontal: false, vertical: true)
      }
      VStack(spacing: 10) {
        if model.profileIssue == nil {
          Button {
            editing = Account(Profile())
          } label: {
            Label(L("Adicionar conexão"), systemImage: "plus").frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent).controlSize(.large)
          if model.profiles.isEmpty {
            Button(L("Experimentar um volume de demonstração")) {
              var p = Profile()
              p.name = "Mountly"
              p.localDisk = true
              p.kind = .demo
              do {
                try model.save(Account(p))
                model.mount(Summary(p))
              } catch { model.alert = error.localizedDescription }
            }.buttonStyle(.link).font(.callout)
          }
        }
        if let msg = model.alert {
          HStack {
            Text(msg).font(.caption)
            Spacer()
            icon("xmark", L("Dispensar")) { model.alert = nil }
          }
        }
      }.padding(.horizontal, 14).padding(.bottom, 14)
      Divider()
      HStack {
        Text(
          model.mounts.isEmpty
            ? L("Nenhum volume montado")
            : model.mounts.count == 1
              ? L("1 volume montado") : String(model.mounts.count) + L(" volumes montados")
        )
        .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button(L("Sair")) { model.quit() }.buttonStyle(.plain).disabled(model.busy)
      }.padding(.horizontal, 16).padding(.vertical, 11)
    }
  }
  func loadTemplate() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.message = L("Revise o servidor antes de inserir suas credenciais.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let file = try FileHandle(forReadingFrom: url)
      defer { try? file.close() }
      editing = try ConnectionTemplate.read(file.read(upToCount: 65537) ?? Data())
    } catch { model.alert = error.localizedDescription }
  }
  func edit(_ p: Summary) {
    opening = Opening(summary: p, browse: false)
  }

  private func open(_ request: Opening) async {
    guard opening?.id == request.id else { return }
    defer { if opening?.id == request.id { opening = nil } }
    do {
      let account = try await model.accountForUnmountedProfile(request.summary)
      guard opening?.id == request.id, editing == nil, exploring == nil, detail == nil,
        !activity, remount == nil, storedOriginals == nil, incoming == nil
      else { return }
      if request.browse { exploring = try account.browser() } else { editing = account }
    } catch is CancellationError {
    } catch {
      if opening?.id == request.id, !Task.isCancelled { model.alert = error.localizedDescription }
    }
  }
  func row(_ p: Summary) -> some View {
    let id = p.id
    let loading = opening?.summary.id == id
    let openingStatus = loading ? L("Abrindo conexão…") : nil
    let mounted = model.mounts[id] != nil
    let local = mounted ? model.bridges[id]?.isLocal == true : p.localDisk == true
    let writable = mounted ? model.bridges[id]?.edits != nil : p.editingDisk == true
    let state: String
    if !mounted {
      state = L("Desmontado")
    } else if writable {
      state = L("Disco local · edição")
    } else if p.readOnly {
      state = local ? L("Disco local · somente leitura") : L("Somente leitura")
    } else {
      state = L("Montado")
    }
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 10) {
        Button {
          if mounted { model.reveal(id) } else { model.mount(p) }
        } label: {
          HStack(spacing: 10) {
            Image(systemName: mounted ? "externaldrive.fill" : "externaldrive").font(.title2)
              .foregroundStyle(mounted ? Color.teal : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
              Text(p.name).lineLimit(1).font(.headline)
              Text(
                p.kind.label + " · "
                  + (model.working[id] ?? openingStatus ?? model.transfers[id] ?? state)
              ).font(.caption).foregroundStyle(.secondary)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(mounted ? L("Abrir no Finder") : L("Montar"))
          .contextMenu {
            if mounted {
              Button(L("Abrir no Finder")) { model.reveal(id) }
              Button(L("Detalhes do volume")) { detail = Detail(summary: p) }
              Button(L("Copiar caminho local")) { model.copyLocation(id) }
              if let service = model.bridges[id]?.storage.cloudCopyService {
                Button(service.menuTitle) { model.showCloudCopy(p) }
                  .disabled(model.updates.staging)
              }
              if writable {
                Button(L("Revisar e enviar…")) { detail = Detail(summary: p) }
                Button(L("Mostrar dados do disco")) { model.showDisk(id) }
              } else if model.bridges[id] != nil {
                Button(L("Salvar cópia offline…")) {
                  activity = true
                  model.copyOffline(id)
                }.disabled(model.copies[id] != nil)
                Button(L("Reconectar")) { Task { await model.reconnect(id) } }.disabled(
                  model.transfers[id] != nil || model.copies[id] != nil)
              }
              Divider()
              Button(L("Ejetar")) { Task { await model.eject(id) } }
            } else {
              Button(L("Montar")) { model.mount(p) }
              if !p.kind.native && p.kind != .demo {
                Button(L("Explorar sem montar")) {
                  opening = Opening(summary: p, browse: true)
                }
              }
              if !p.kind.native && p.kind != .crypt {
                if local {
                  Button(L("Montar como volume de rede")) { model.mount(p, local: false) }
                } else {
                  Button(L("Montar como disco local (somente leitura)")) {
                    model.mount(p, local: true)
                  }
                }
              }
              if EditSession.exists(id) {
                Button(L("Recuperar originais sem montar…")) {
                  opening = nil
                  storedOriginals = p
                }.disabled(!model.canReviewPending(id))
                if writable {
                  Button(L("Verificar formato do disco…")) {
                    model.checkDiskFormat(p)
                  }.disabled(!model.canReviewPending(id))
                }
                if writable, p.editCapacity != .extraLarge {
                  Menu(L("Ampliar disco de edição")) {
                    ForEach(
                      EditCapacity.allCases.filter {
                        $0.rawValue > (p.editCapacity ?? .standard).rawValue
                      }, id: \.self
                    ) { capacity in
                      Button(String(capacity.rawValue) + " GiB…") {
                        model.expand(p, to: capacity)
                      }
                    }
                  }
                }
                if FileManager.default.fileExists(atPath: DiskExpansion.archive(id).path) {
                  Button(L("Mostrar discos anteriores")) {
                    NSWorkspace.shared.open(DiskExpansion.archive(id))
                  }
                }
                Button(L("Mostrar dados do disco")) { model.showDisk(id) }
                Button(L("Mover disco de edição para o Lixo…")) { model.trashDisk(id) }
                  .disabled(!model.canReviewPending(id))
              }
              Button(L("Editar conexão")) { edit(p) }
            }
            if p.kind.web && EditSession.exists(id) {
              Button(L("Versões recebidas…")) {
                opening = nil
                incoming = p
              }.disabled(!model.canReviewPending(id))
            }
          }
        if p.readOnly || (local && !writable) {
          Image(systemName: "lock").font(.caption).foregroundStyle(.secondary).help(
            L("Somente leitura"))
        }
        icon("pencil", L("Editar ") + p.name) { if mounted { remount = p } else { edit(p) } }
          .disabled(model.profileIssue != nil)
        if mounted {
          if p.kind != .crypt { FavoritesMenu(model: model, id: id) }
          icon("info.circle", L("Detalhes do volume")) { detail = Detail(summary: p) }
          icon("eject", L("Ejetar ") + p.name) { Task { await model.eject(id) } }
        } else {
          Button(L("Montar")) { model.mount(p) }.controlSize(.small)
        }
      }.disabled(
        model.working[id] != nil || model.unconfirmed[id] != nil
          || (!mounted && model.profileIssue != nil))
      if let reason = model.ruleCaption(p) {
        Label(reason, systemImage: "network")
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityLabel(L("Regra de montagem") + " · " + reason)
      }
      if writable && mounted {
        if model.bridges[id]?.legacyEditingDisk == true {
          Button {
            detail = Detail(summary: p)
          } label: {
            Label(
              L("Disco exFAT · conferir pastas grandes"), systemImage: "exclamationmark.triangle")
          }.buttonStyle(.link).font(.caption)
        }
        AutomaticControls(model: model, id: id).font(.caption).controlSize(.small)
          .disabled(model.working[id] != nil)
        HStack {
          Button(L("Revisar e enviar…")) { detail = Detail(summary: p) }.buttonStyle(.link)
          if let report = model.reports[id], report.conflicts > 0 {
            Text(L("Conflitos") + " · " + String(report.conflicts)).foregroundStyle(.orange)
          }
          if model.serverJobs[id] != nil {
            Button(L("Cancelar")) { model.serverJobs[id]?.cancel() }
          }
        }.font(.caption)
        ListCheckMenu(model: model, id: id) { reference in
          if model.listChecks[id]?.hasIncoming == true {
            opening = nil
            incoming = p
          } else {
            detail = Detail(summary: p, list: reference)
          }
        }
      }
      if model.shareChecks[id]?.job != nil {
        Button(L("Ver conferência…")) { detail = Detail(summary: p) }.buttonStyle(.link).font(
          .caption)
      }
      CancelRecovery(model: model, id: id)
      if model.indexing.contains(id) {
        Button(L("Cancelar")) { model.cancelIndexing(id) }.controlSize(.small)
      } else if loading {
        Button(L("Cancelar")) { opening = nil }.controlSize(.small)
      }
      if let message = model.issues[id] { Text(message).font(.caption).foregroundStyle(.orange) }
      if let warnings = model.saveWarnings[id] {
        Button {
          selectedSave = id
          activity = true
        } label: {
          Label(warnings.title, systemImage: "exclamationmark.triangle")
        }
        .buttonStyle(.link).font(.caption).foregroundStyle(.orange)
        .help(L("Transferências"))
      }
      if let notices = model.readIssues[id] {
        Button {
          selectedRead = id
          activity = true
        } label: {
          Label(
            ReadActivity.Interruption.summary(notices),
            systemImage: "exclamationmark.triangle")
            .lineLimit(2).truncationMode(.middle)
        }
        .buttonStyle(.link).font(.caption).foregroundStyle(.orange)
        .help(L("Transferências"))
      }
      if model.unconfirmed[id] != nil {
        Button(L("Conferir ejeção")) { Task { await model.recheckEjection(id) } }
          .buttonStyle(.link).font(.caption).disabled(model.checkingEjections.contains(id))
      }
      if model.unavailableJournals.contains(id) {
        Button { activity = true } label: {
          Label(L("Não foi possível ler a pasta de recuperação."), systemImage: "exclamationmark.triangle")
        }.buttonStyle(.link).font(.caption).foregroundStyle(.orange)
      } else if let pending = model.pending[id], pending > 0 {
        Button(L("Ver pendências") + " (\(pending))") { activity = true }.buttonStyle(.link).font(
          .caption)
      }
    }.padding(8)
  }
  func warningProfiles(startingWith selected: UUID?) -> [Summary] {
    var profiles = model.profiles.filter { model.readIssues[$0.id] != nil }
    if let selected, let index = profiles.firstIndex(where: { $0.id == selected }), index > 0 {
      let first = profiles.remove(at: index)
      profiles.insert(first, at: 0)
    }
    return profiles
  }
  private var readWarnings: some View {
    ForEach(warningProfiles(startingWith: selectedRead)) { p in
      if let notices = model.readIssues[p.id], let bridge = model.bridges[p.id] {
        SystemReads(
          name: p.name, meter: bridge.storage.readActivity,
          readOnlyDisk: bridge.isLocal && bridge.edits == nil
        ).interrupted(notices)
      }
    }
  }

  var transfers: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          icon("chevron.backward", L("Voltar")) { activity = false }
          Text(L("Transferências")).font(.headline)
        }
        Divider()
        if selectedSave == nil && !model.readIssues.isEmpty { readWarnings }
        if !model.saveWarnings.isEmpty {
          SaveWarningList(model: model, selected: selectedSave)
        }
        if selectedSave != nil && !model.readIssues.isEmpty { readWarnings }
        if let message = model.alert {
          HStack {
            Text(message).font(.caption).foregroundStyle(.orange)
            Spacer()
            icon("xmark", L("Dispensar")) { model.alert = nil }
          }
        }
        Group {
          if model.profiles.contains(where: {
            $0.kind == .s3 && model.mounts[$0.id] != nil && model.bridges[$0.id]?.edits == nil
          }) {
            Menu(L("Copiar link S3 por 15 minutos…")) {
              ForEach(model.profiles) { p in
                if p.kind == .s3 && model.mounts[p.id] != nil && model.bridges[p.id]?.edits == nil {
                  Button(p.name) { model.presign(p) }.disabled(model.working[p.id] != nil)
                }
              }
            }
          }
        }
        if model.bridges.values.contains(where: { $0.edits == nil }) {
          Menu(L("Salvar cópia offline…")) {
            ForEach(model.profiles) { p in
              if let bridge = model.bridges[p.id], bridge.edits == nil {
                Button(p.name) { model.copyOffline(p.id) }.disabled(
                  model.working[p.id] != nil || model.copies[p.id] != nil)
              }
            }
          }
        }
        if !model.copyQueue.isEmpty {
          CopyQueueSection(model: model)
        }
        if model.transfers.isEmpty && model.copies.isEmpty && model.copyQueue.isEmpty
          && model.readIssues.isEmpty
        {
          Text(L("Nenhuma transferência gerenciada pelo Mountly.")).foregroundStyle(.secondary)
        }
        VStack(spacing: 0) {
          ForEach(model.profiles) { p in
            if let bridge = model.bridges[p.id] {
              SystemReads(
                name: p.name, meter: bridge.storage.readActivity,
                readOnlyDisk: bridge.isLocal && bridge.edits == nil,
                supportsVerifiedCopy: bridge.edits == nil)
            }
          }
        }
        ForEach(model.profiles) { p in
          let jobs = model.uploads[p.id] ?? [:]
          let copy = model.copies[p.id]
          if copy != nil || !jobs.isEmpty {
            Text(p.name).font(.headline)
            VolumeTransferSummary(copy: copy, other: model.secondaryCopies[p.id], uploads: jobs)
            if let copy { CopyProgress(model: model, job: copy) }
            ForEach(jobs.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { key in
              if let job = jobs[key] {
                UploadDetails(job: job)
              }
            }
          }
          if model.pendingCount(p.id) != 0, model.transfers[p.id] == nil {
            Text(p.name).font(.headline)
            PendingRows(model: model, id: p.id)
          }
        }
        if !model.history.isEmpty {
          Divider()
          HStack {
            Text(L("Nesta sessão")).font(.headline)
            Spacer()
            Button(L("Limpar")) { model.history = [] }.buttonStyle(.link)
          }
          ForEach(model.history) { item in
            HStack {
              Text(verbatim: item.text).lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: item.text))
              Spacer()
              Text(item.time, style: .time).foregroundStyle(.secondary)
            }.font(.callout)
          }
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
    }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 440).fixedSize(
      horizontal: false, vertical: true)
  }
}
@MainActor func icon(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View
{
  Button(action: action) {
    Image(systemName: symbol).frame(width: 24, height: 24).contentShape(Rectangle())
  }
  .buttonStyle(.plain).help(label).accessibilityLabel(label)
}

struct LargeCatalogOption: View {
  @Binding var profile: Profile
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Toggle(
        L("Índice temporário para catálogos grandes"),
        isOn: Binding(
          get: { profile.largeCatalog == true },
          set: { profile.largeCatalog = $0 ? true : nil }))
      if profile.largeCatalog == true {
        Toggle(
          L("Agrupar pastas acima de 16.384 itens"),
          isOn: Binding(
            get: { profile.groupLargeFolders != false },
            set: { profile.groupLargeFolders = $0 ? nil : false })
        ).controlSize(.small)
        Text(
          profile.groupLargeFolders == false
            ? L("Sem os grupos, o Finder pode demorar para abrir arquivos em pastas grandes.")
            : L(
              "O Finder mostra grupos de até 4.096 itens. Eles também aparecem ao copiar a pasta inteira pelo Finder."
            )
        )
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Text(
          profile.kind == .s3
            ? L(
              "Até um milhão de itens. Usa espaço temporário no Mac e confere a versão dos arquivos. A montagem pode levar alguns minutos."
            )
            : L(
              "Até um milhão de itens. Usa espaço temporário no Mac. Reabrir um arquivo pode exigir uma nova leitura da pasta no servidor."
            )
        )
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

struct Editor: View {
  @ObservedObject var model: Manager
  @State var account: Account
  let close: () -> Void
  @State private var testTask: Task<Void, Never>?
  private var testing: Bool { testTask != nil }
  @State private var confirm = false
  @State private var originalDestination: S3BatchRecord.Destination?
  @State private var checkingBatches: S3BatchRecord.Destination?
  @State private var confirmDestination: S3BatchRecord.Destination?
  @State var advanced = false
  @State var restoreFavorites = false
  var restoring: SettingsArchive.Connection? = nil
  var signIn: ((Account) -> Void)? = nil
  var inLoginWindow = false
  #if DEBUG
    var probe: ExpansionProbe?
    @Environment(\.connectionProbe) private var connectionProbe
  #endif
  @State private var status: EditorFeedback?
  @State private var browser: Storage?
  @State private var setup: S3Setup?
  @State private var choosingRemote: UUID?
  private var needsRemote: Bool {
    choosingRemote != nil || account.requiredCloudAddress != nil
  }
  var body: some View {
    if let setup {
      S3SetupView(profile: account.profile, draft: setup, cancel: { self.setup = nil }) {
        endpoint in
        do {
          try account.applyS3Endpoint(endpoint)
          if restoring?.matches(account.profile) != true { restoreFavorites = false }
          status = nil
        } catch {
          status = EditorFeedback(error)
        }
        self.setup = nil
      }
    } else if let browser {
      RemoteExplorer(
        model: model, storage: browser, choosingProfile: false, back: { self.browser = nil }
      ) {
        path in
        account.profile.root = try account.scoped(to: path).profile.root
        status = nil
        self.browser = nil
      }
    } else {
      form
    }
  }
  @ViewBuilder private var form: some View {
    let editing = model.profiles.contains(where: { $0.id == account.profile.id })
    let kind = account.profile.kind
    // Keep the scroll viewport independent of the disclosure's content height.
    // Otherwise the menu and scroller resize each other at the overflow boundary.
    let available = min(460, max(180, (NSScreen.main?.visibleFrame.height ?? 680) - 220))
    #if DEBUG
      let viewport = probe?.viewport ?? available
    #else
      let viewport = available
    #endif
    let hasLimits = kind.web || kind.usesRename || kind.cloud
    VStack(spacing: 12) {
      HStack {
        icon("chevron.backward", L("Voltar"), close)
        Text(editing ? L("Editar conexão") : L("Nova conexão")).font(.headline)
        Spacer()
        icon("square.and.arrow.up", L("Exportar modelo de conexão"), saveTemplate).disabled(testing)
        if editing { icon("trash", L("Remover conexão")) { confirm = true }.disabled(testing) }
      }
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          TextField(L("Nome no Finder"), text: $account.profile.name)
          Picker(L("Protocolo"), selection: $account.profile.kind) {
            ForEach(Provider.allCases) { Text($0.label).tag($0) }
          }.disabled(editing).onChange(of: kind) { _, new in
            choosingRemote = nil
            let id = account.profile.id
            let name = account.profile.name
            account = Account(Profile())
            account.profile.id = id
            account.profile.name = name
            account.profile.kind = new
            account.profile.port = new.port
            status = nil
          }
          if kind.native {
            TextField(L("Servidor"), text: $account.profile.host)
            if kind == .nfs {
              HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                  Text(L("Porta NFS")).font(.caption)
                  TextField(L("Porta NFS"), value: $account.profile.port,
                    format: .number.grouping(.never))
                }
                VStack(alignment: .leading, spacing: 4) {
                  Text(L("Porta de montagem (v3)")).font(.caption)
                  TextField(L("Automática"), value: $account.profile.nfsMountPort,
                    format: .number.grouping(.never))
                    .accessibilityLabel(L("Porta de montagem NFSv3 (opcional)"))
                }
              }
              Text(L("Deixe a porta de montagem vazia para o Mac localizar o serviço automaticamente."))
                .font(.caption).foregroundStyle(.secondary)
            } else {
              TextField(L("Porta"), value: $account.profile.port, format: .number.grouping(.never))
            }
            TextField(
              kind == .smb ? L("Compartilhamento") : L("Caminho exportado"),
              text: $account.profile.root)
            if kind == .smb {
              Toggle(L("Conectar como convidado"), isOn: Binding(
                get: { account.profile.smbGuest == true },
                set: { account.profile.smbGuest = $0 ? true : nil }))
            }
            Toggle(L("Somente leitura"), isOn: $account.profile.readOnly)
            Text(
              L(
                "O macOS cuida da autenticação, da montagem e do nome no Finder. Alterações são enviadas diretamente ao servidor."
              )
            ).font(.caption).foregroundStyle(.secondary)
          } else if kind.cloud {
            cloudFields(kind, editing: editing)
            folderField(kind).disabled(needsRemote)
            if kind == .crypt {
              Text(
                L(
                  "O rclone gerencia as chaves. Arquivos abertos, prévias e cópias ficam legíveis no Mac. Sem favoritos, histórico por arquivo ou cache em SSD do Mountly."
                )
              )
              .font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            }
          } else if kind != .demo {
            ServerAddressFields(account: $account) {
              setup = S3Setup(editing: account.profile)
            }
            folderField(kind)
            if account.profile.awsProfile != nil {
              TextField(
                L("Perfil da AWS CLI"),
                text: Binding(
                  get: { account.profile.awsProfile ?? "" },
                  set: { account.profile.awsProfile = $0 }))
              TextField(L("Conta AWS (12 dígitos)"), text: $account.profile.user)
              Text(
                L(
                  "Use uma conta que seja proprietária do bucket. Entre na AWS CLI antes de montar."
                )
              )
              .font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            } else if kind == .sftp {
              SSHCredentialFields(account: $account)
            } else {
              TextField(
                kind == .s3 ? "Access key ID" : L("Usuário"), text: $account.serverField(\.user))
              SecureField(
                kind == .s3 ? "Secret access key" : L("Senha"),
                text: $account.secretField(\.secret))
              if kind == .s3 {
                SecureField(L("Token de sessão (opcional)"), text: $account.secretField(\.token))
              }
            }
            if kind.protectedFTP {
              Text(
                kind == .implicitFTPS
                  ? L("O TLS começa ao conectar. A porta padrão é 990.")
                  : L("O servidor recebe o pedido de TLS antes do login. A porta padrão é 21.")
              ).font(.caption).foregroundStyle(.secondary)
            }
            if kind == .ftp {
              Toggle(
                L("Aceito enviar dados e senha sem criptografia"), isOn: $account.profile.allowPlain
              ).foregroundStyle(.orange)
            }
            if kind.writable {
              Toggle(L("Somente leitura"), isOn: $account.profile.readOnly)
                .onChange(of: account.profile.readOnly) { _, on in
                  if on { account.profile.autoUpload = nil }
                  if !on, account.profile.protectFinderDeletes == nil,
                    !model.profiles.contains(where: { $0.id == account.profile.id })
                  {
                    account.profile.protectFinderDeletes = true
                  }
                }
              if !account.profile.readOnly {
                Text(
                  kind.usesFTP
                    ? L(
                      "Use apenas um escritor por pasta. O FTP pode sobrescrever um arquivo criado por outro cliente entre a última consulta e a publicação. Para pastas compartilhadas, mantenha Somente leitura."
                    )
                    : kind.usesRename
                      ? L(
                        "Escrita experimental. Ao substituir, o Mountly guarda o original não vazio como Mountly-backup no servidor. Evite edições simultâneas."
                      )
                      : L(
                        "Escrita experimental. Use uma pasta de teste. Substituições e edição simultânea têm restrições."
                      )
                ).font(.caption).foregroundStyle(.orange)
                if kind.usesFTP {
                  Toggle(
                    L("Só o Mountly neste Mac grava nesta pasta"),
                    isOn: $account.profile.exclusiveFTPWriter
                  )
                  .fixedSize(horizontal: false, vertical: true)
                }
                if !account.profile.requestsEditingDisk {
                  if kind == .s3 {
                    Text(
                      account.profile.requiresS3RemovalHistory
                        ? L("Mover ou apagar exige versionamento ativo e acesso ao histórico. Para mover, reserve espaço no Mac para uma cópia do arquivo.")
                        : L("Para mover ou renomear, ative o versionamento, permita o acesso ao histórico e reserve espaço no Mac para uma cópia do arquivo.")
                    )
                      .font(.caption).foregroundStyle(.secondary)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                  Toggle(
                    kind.web
                      ? L("Exigir lixeira pelo Finder") : L("Bloquear exclusões pelo Finder"),
                    isOn: Binding(
                      get: { account.profile.protectFinderDeletes == true },
                      set: { account.profile.protectFinderDeletes = $0 }))
                  if account.profile.protectFinderDeletes == true {
                    Text(
                      kind.web
                        ? L(
                          "Somente arquivos com versão confirmada. A cópia fica na pasta até remoção manual ou por regra do servidor. Pastas e exclusões sem garantia são bloqueadas."
                        )
                        : L(
                          "O Finder pode apagar o destino ao substituir. Com o bloqueio ativo, copie com outro nome."
                        )
                    )
                    .font(.caption).foregroundStyle(.secondary).fixedSize(
                      horizontal: false, vertical: true)
                  }
                }
              }
            }
          }
          if hasLimits {
            DisclosureGroup(L("Limites desta conexão"), isExpanded: $advanced) {
              VStack(alignment: .leading, spacing: 8) {
                if !kind.cloud {
                  limit(L("Cache de pastas (s)"), $account.profile.ttl)
                  limit(L("Transferência (KiB/s)"), $account.profile.bandwidth)
                  Text(L("Zero usa os ajustes gerais.")).font(.caption).foregroundStyle(.secondary)
                }
                memoryPicker
                if kind.usesUnixListing {
                  ServerTimeZonePicker(selection: $account.profile.listingTimeZone)
                }
                if kind != .crypt {
                  Toggle(
                    L("Registrar atividades por arquivo"),
                    isOn: Binding(
                      get: { account.profile.recordActivity == true },
                      set: { account.profile.recordActivity = $0 }))
                  Text(
                    L("Guarda caminhos e resultados neste Mac. Consulte ou limpe em Recuperação.")
                  )
                  .font(.caption).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
                }
                Toggle(
                  L("Economizar energia na bateria"),
                  isOn: Binding(
                    get: { account.profile.saveBattery == true },
                    set: { account.profile.saveBattery = $0 }))
                Text(
                  L(
                    "A RAM limita blocos e leituras opcionais. O consumo total do app inclui outros dados. Na bateria, reduzimos a antecipação adaptativa e o paralelismo."
                  )
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(
                  horizontal: false, vertical: true)
              }
            }
          }
          if kind == .s3 && account.profile.canWrite {
            DisclosureGroup(L("Armazenamento no S3")) {
              S3ClassPicker(profile: $account.profile)
            }
          }
          if account.profile.requestsWriteAccess && !kind.native {
            Toggle(
              L("Disco local com edição"),
              isOn: Binding(
                get: { account.profile.localEdits == true },
                set: {
                  account.profile.localEdits = $0
                  if !$0 { account.profile.autoUpload = nil }
                }))
            if account.profile.requestsEditingDisk {
              if !EditSession.exists(account.profile.id) {
                Picker(
                  L("Espaço virtual para edições"),
                  selection: Binding(
                    get: { account.profile.editCapacity ?? .standard },
                    set: { account.profile.editCapacity = $0 }
                  )
                ) {
                  ForEach(EditCapacity.allCases, id: \.self) { capacity in
                    Text(String(capacity.rawValue) + " GiB").tag(capacity)
                  }
                }
                Text(
                  L(
                    "Definido na primeira montagem. Acima de 32 GiB, o Mac precisa de espaço para as edições, uma cópia de recuperação e os originais necessários."
                  )
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(
                  horizontal: false, vertical: true)
              } else {
                Text(
                  L(
                    "Para ampliar, prepare os originais offline, ejete pelo Mountly e abra o menu de contexto da conexão."
                  )
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(
                  horizontal: false, vertical: true)
              }
              Toggle(
                L("Envio automático"),
                isOn: Binding(
                  get: { account.profile.autoUpload == true },
                  set: { account.profile.autoUpload = $0 }))
              if account.profile.autoUpload != true {
                Toggle(
                  L("Guardar versões dos rascunhos no Mac"),
                  isOn: Binding(
                    get: { account.profile.keepDrafts == true },
                    set: { account.profile.keepDrafts = $0 }))
                if account.profile.keepDrafts == true {
                  Text(
                    L(
                      "Baixa os originais. Após 3 s sem alterações, guarda uma cópia local de cada arquivo compatível. Usa espaço até você remover as versões. Não envia ao servidor."
                    )
                  )
                  .font(.caption).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
                }
              }
              Text(
                account.profile.autoUpload == true
                  ? L(
                    "Envia arquivos novos e substitui versões verificáveis após 3 s sem alterações. Pode enviar documentos ainda abertos. Exclusões ficam no Mac."
                  )
                  : L(
                    "Salva as alterações neste Mac. Use Revisar e enviar para publicá-las. Excluir no disco não apaga no servidor."
                  )
              ).font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            }
          }
          if !kind.native && !account.profile.requestsWriteAccess {
            if kind != .crypt {
              Toggle(
                L("Montar como disco local"),
                isOn: Binding(
                  get: { account.profile.localDisk == true },
                  set: { account.profile.localDisk = $0 })
              )
            }
            if account.profile.usesLocalDisk {
              Text(
                L(
                  "Somente leitura. Indexa as subpastas ao montar e busca o conteúdo sob demanda. Remonte para ver mudanças."
                )
              ).font(.caption).foregroundStyle(.secondary)
            }
          }
          if account.profile.usesLocalDisk {
            if kind.supportsLargeCatalog && account.profile.readOnly {
              LargeCatalogOption(profile: $account.profile)
            }
          }
          if !kind.native {
            Toggle(
              L("Ocultar o disco na barra lateral do Finder"),
              isOn: $account.profile.hiddenInFinder)
            if account.profile.hiddenInFinder {
              Text(
                L(
                  "Abra o disco pelo menu do Mountly. O macOS ainda pode ler dados ao gerar prévias ou indexar arquivos."
                )
              )
              .font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            }
          }
          if let restoring, !restoring.favorites.isEmpty, restoring.matches(account.profile) {
            Toggle(L("Restaurar favoritos nesta conta"), isOn: $restoreFavorites)
          }
          Toggle(L("Montar automaticamente"), isOn: $account.profile.auto)
          if account.profile.auto {
            Picker(L("Tipo de rede"), selection: $account.profile.networkRule) {
              Text(L("Qualquer tipo")).tag(MountNetwork?.none)
              ForEach(MountNetwork.allCases, id: \.self) { rule in
                Text(rule.title).tag(Optional(rule)).disabled(
                  rule == .ethernet && account.profile.wifiRequired)
              }
            }
            if account.profile.networkRule == .vpn {
              Text(
                L(
                  "Qualquer VPN reconhecida pelo macOS pode acionar a montagem. A regra não garante a rota do tráfego nem ejeta o volume ao desconectar."
                )
              )
              .font(.caption).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
            }
            if account.profile.networkRule != .ethernet || account.profile.wifiRequired {
              TextField(
                L("Somente nesta rede Wi-Fi (opcional)"),
                text: Binding(
                  get: { account.profile.wifi ?? "" },
                  set: { account.profile.wifi = $0.isEmpty ? nil : $0 }))
            }
            if account.profile.wifiRequired {
              Text(
                L(
                  "Ao abrir o app ou entrar nesta rede. A saída da rede mantém os arquivos montados. O nome da rede não comprova a identidade do servidor."
                )
              ).font(.caption).foregroundStyle(.secondary)
              Button(L("Permitir identificação da rede…")) {
                do { try model.authorizeWiFi() } catch {
                  status = EditorFeedback(error)
                }
              }
            } else if account.profile.networkRule != nil {
              Text(
                L(
                  "Monta ao entrar em uma rede compatível. Mudar de rede mantém os volumes montados."
                )
              )
              .font(.caption).foregroundStyle(.secondary)
            } else {
              Text(L("Ao abrir o Mountly em qualquer rede.")).font(.caption).foregroundStyle(
                .secondary)
            }
          }
        }.textFieldStyle(.roundedBorder).disabled(testing)
      }
      // The menu owns its height. In the resizable login window, reserve the
      // header and action row first and let only the form take the remaining space.
      .frame(height: hasLimits && !inLoginWindow ? viewport : nil, alignment: .top)
      .frame(maxHeight: inLoginWindow ? .infinity : viewport)
      .scrollBounceBehavior(.basedOnSize)
      .fixedSize(horizontal: false, vertical: !inLoginWindow)
      #if DEBUG
        .onAppear {
          probe?.expanded = $advanced
          connectionProbe?.form(
            account: $account, status: $status, running: $testTask,
            start: startTesting, cancel: cancelEditing)
        }
      #endif
      .transaction(value: advanced) {
        $0.animation = nil
        $0.disablesAnimations = true
      }
      if let status { status.view }
      HStack {
        Button(
          testing ? L("Testando…") : (kind.native ? L("Validar endereço") : L("Testar conexão")),
          action: startTesting
        ).disabled(testing || needsRemote)
        Spacer()
        Button(L("Cancelar"), action: cancelEditing).keyboardShortcut(.cancelAction)
        Button(L("Salvar")) {
          guard !testing, !needsRemote else { return }
          if editing, let next = S3BatchRecord.Destination(account.profile),
            next != originalDestination
          {
            checkingBatches = next
          } else {
            save()
          }
        }.keyboardShortcut(.defaultAction)
          .disabled(testing || needsRemote || account.profile.needsFTPConfirmation)
      }
    }.padding(16)
      .disabled(checkingBatches != nil)
      .onAppear {
        if editing, originalDestination == nil {
          originalDestination = S3BatchRecord.Destination(account.profile)
        }
      }
      .onDisappear {
        stopTesting()
        checkingBatches = nil
        confirmDestination = nil
      }
      .task(id: checkingBatches) {
        guard let requested = checkingBatches else { return }
        let found = try? await Journal.inspectPending(account.profile.id, base: S3BatchRecord.root)
        guard !Task.isCancelled, checkingBatches == requested else { return }
        checkingBatches = nil
        guard requested == S3BatchRecord.Destination(account.profile) else { return }
        if found == false { save() } else { confirmDestination = requested }
      }
      .onChange(of: account.profile) { old, new in
        if old.host != new.host || old.user != new.user || restoring?.matches(new) != true {
          restoreFavorites = false
        }
        status = nil
      }.onChange(of: account.secret) { status = nil }.onChange(of: account.token) { status = nil }
      .confirmationDialog(
        L("Remover este perfil e suas credenciais?"), isPresented: $confirm
      ) {
        Button(L("Remover perfil"), role: .destructive) {
          do {
            try model.remove(account.profile.id, expecting: account.profile)
            close()
          } catch {
            status = EditorFeedback(error)
          }
        }
      } message: {
        removalNotice
      }
      .confirmationDialog(
        L("Mudar o destino desta conexão S3?"),
        isPresented: Binding(
          get: { confirmDestination != nil }, set: { if !$0 { confirmDestination = nil } }),
        titleVisibility: .visible, presenting: confirmDestination
      ) { destination in
        Button(L("Salvar novo destino")) {
          guard destination == S3BatchRecord.Destination(account.profile) else { return }
          save()
        }
        Button(L("Cancelar"), role: .cancel) {}
      } message: { _ in
        Text(batchNotice)
      }
  }

  @ViewBuilder private func cloudFields(_ kind: Provider, editing: Bool) -> some View {
    if let address = account.cloudAddress ?? account.requiredCloudAddress {
      Text(verbatim: address).font(.body.weight(.medium)).privacySensitive()
        .fixedSize(horizontal: false, vertical: true)
      if let destination = account.cloudDestination {
        Text(verbatim: destination).font(.callout).privacySensitive()
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      }
    } else {
      CloudRemoteField(provider: kind, name: $account.profile.host, request: $choosingRemote)
        .id(kind)
    }
    let firstLogin = !editing && account.cloudAddress == nil
    let renewal = editing && account.cloudAddress != nil
    let offersLogin = kind.supportsBrowserLogin && (firstLogin || renewal)
    if offersLogin {
      Button(account.cloudAddress == nil ? L("Entrar pelo navegador…") : L("Entrar novamente…")) {
        if let signIn {
          signIn(account)
        } else if model.showCloudLogin(account, restoring: restoring) {
          close()
        }
      }.disabled(testing || !account.maySignIn || choosingRemote != nil)
        .help(
          account.maySignIn
            ? L("Continuar no navegador") : L("Apague o nome do remoto para entrar pelo navegador.")
        )
    }
    Group {
      if account.requiredCloudAddress != nil {
        Text(L("Entre de novo para criar uma conexão independente com esta pasta."))
      } else if account.cloudAddress != nil {
        Text(
          kind == .dropbox
            ? L("Acesso direto ao Dropbox, somente para leitura.")
            : L("Esta conta usa o rclone somente para leitura."))
      } else if offersLogin && kind == .dropbox {
        Text(
          L(
            "Escolha um remoto do rclone ou entre com a App key do seu aplicativo Dropbox. Somente leitura."
          ))
      } else if offersLogin {
        Text(
          L("Escolha um remoto ou entre pelo navegador. Requer rclone instalado. Somente leitura."))
      } else {
        Text(L("Requer rclone configurado no Mac. Acesso somente para leitura, sob demanda."))
      }
    }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }

  private var memoryPicker: some View {
    Picker(
      L("RAM para leitura"),
      selection: Binding(
        get: { account.profile.volumeMemory ?? .automatic },
        set: { account.profile.volumeMemory = $0 == .automatic ? nil : $0 }
      )
    ) {
      ForEach(VolumeMemory.allCases, id: \.self) { value in
        switch value {
        case .automatic: Text(L("Automático")).tag(value)
        case .disabled: Text(L("Desativado")).tag(value)
        default:
          Text(
            value.rawValue < 1024
              ? "\(value.rawValue) KiB" : "\(value.rawValue / 1024) MiB"
          ).tag(value)
        }
      }
    }
  }

  @ViewBuilder private var removalNotice: some View {
    let kind = account.profile.kind
    if kind == .s3 || kind == .dav {
      Text(batchNotice)
    } else if ReceiptSection.cloud.matches(kind),
      (account.cloudAddress ?? account.requiredCloudAddress) != nil
    {
      Text(
        L(
          "Confira os envios sem confirmação antes de remover a conexão. Os registros permanecem em Ajustes → Avançado → Dados locais → Registros neste Mac, mas a conferência remota exige esta conexão."
        ) + folderCode)
    }
  }

  private var folderCode: String {
    "\n" + L("Pasta") + " · " + String(account.profile.id.uuidString.prefix(8))
  }

  private var batchNotice: String {
    L(
      "Os registros de lotes permanecem no Mac. Abra Ajustes → Avançado → Dados locais → Registros neste Mac. As confirmações valem apenas para o destino original."
    )
      + folderCode
  }

  private func save() {
    do {
      try model.save(account, restoring: restoring, restoreFavorites: restoreFavorites)
      close()
    } catch {
      status = EditorFeedback(error)
    }
  }

  func saveTemplate() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Mountly.json"
    panel.message =
      L(
        "Inclui nome, servidor, porta, pasta, bucket, região e limites. Credenciais e chaves ficam de fora."
      )
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let data = try ConnectionTemplate(account.profile).encoded()
      _ = try ConnectionTemplate.read(data)
      try data.write(to: url, options: .atomic)
      status = EditorFeedback(L("Modelo exportado."), success: true)
    } catch {
      status = EditorFeedback(error)
    }
  }
  func limit(_ name: String, _ value: Binding<Int>) -> some View {
    HStack {
      Text(name)
      Spacer()
      TextField("0", value: value, format: .number.grouping(.never)).frame(width: 75)
    }
  }
  private func folderField(_ kind: Provider) -> some View {
    HStack {
      TextField(
        kind == .s3 ? L("Prefixo (opcional)") : L("Pasta remota (opcional)"),
        text: $account.profile.root)
      icon("folder", L("Explorar sem montar")) {
        do { browser = try account.browser() } catch {
          status = EditorFeedback(error)
        }
      }
    }
  }
  private func cancelEditing() {
    if testing {
      stopTesting()
    } else if choosingRemote != nil {
      choosingRemote = nil
    } else {
      close()
    }
  }

  private func startTesting() {
    guard !testing, !needsRemote else { return }
    status = nil
    // Consecutive retries can land in one SwiftUI update. Start the actual
    // request in the button action so rendering cannot coalesce it away.
    testTask = Task { [account] in
      guard !Task.isCancelled else { return }
      await test(account)
    }
  }

  private func stopTesting() {
    testTask?.cancel()
    testTask = nil
  }

  private func check(_ draft: Account) async throws -> ConnectionResult {
    #if DEBUG
      if let connectionProbe { return try await connectionProbe.test() }
    #endif
    return try await draft.testConnection()
  }

  private func test(_ draft: Account) async {
    let result: EditorFeedback
    do {
      result = EditorFeedback(try await check(draft), for: draft.profile.kind)
    } catch {
      result = EditorFeedback(error, testing: draft.profile.kind)
    }
    // Cancellation and publishing this result both run on the main actor.
    guard !Task.isCancelled else { return }
    testTask = nil
    status = result
  }
}
