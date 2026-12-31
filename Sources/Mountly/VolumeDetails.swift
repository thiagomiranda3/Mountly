import MountCore
import SwiftUI

struct VolumeDetails: View {
  @ObservedObject var model: Manager
  let summary: Summary
  var list: OfflineSelectionReference?
  let back: () -> Void
  enum Activity {
    case busy(VolumeHealth)
    case complete(Storage.Statistics)
  }
  var initialActivity: Activity?
  @State var files = false
  @State var health = false
  @State private var recovery = false
  var id: UUID { summary.id }
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack {
        icon("chevron.backward", L("Voltar"), back)
        Text(summary.name).font(.headline).lineLimit(1)
        Spacer()
        Text(summary.kind.label).font(.caption).foregroundStyle(.secondary)
        if model.bridges[id] != nil {
          icon(
            recovery ? "xmark.circle" : "clock.arrow.circlepath",
            recovery ? L("Voltar") : L("Recuperação")
          ) {
            health = false
            recovery.toggle()
          }
          icon(health ? "xmark.circle" : "stethoscope", health ? L("Voltar") : L("Saúde do volume"))
          {
            recovery = false
            health.toggle()
          }
        }
        icon("folder", L("Abrir no Finder")) { model.reveal(id) }
      }
      if let bridge = model.bridges[id] {
        if recovery {
          RecoveryCenter(model: model, bridge: bridge) { recovery = false }
        } else if health {
          VolumeHealthView(storage: bridge.storage, pending: model.pendingCount(id)) {
            model.pendingFolder(id)
          }
        } else if let edits = bridge.edits {
          ReviewEdits(
            model: model, id: id, session: edits, page: list == nil ? 0 : 2, requestedList: list)
        } else {
          Picker("", selection: $files) {
            Text(L("Atividade")).tag(false)
            Text(L("Arquivos")).tag(true)
          }.pickerStyle(.segmented).labelsHidden()
          if bridge.isLocal {
            HStack {
              Label(L("Disco local · só leitura"), systemImage: "externaldrive.fill")
                .foregroundStyle(
                  .teal)
              Spacer()
              Button(L("Remontar")) { Task { await model.remountLocal(id) } }.disabled(
                model.working[id] != nil || model.copies[id] != nil)
            }
            Text(L("Remonte para atualizar os arquivos e pastas.")).font(.caption).foregroundStyle(
              .secondary)
          }
          if files {
            DirectoryBrowser(model: model, id: id, bridge: bridge)
          } else {
            VolumeActivity(
              model: model, id: id, storage: bridge.storage, sample: initialActivity
            ).id(ObjectIdentifier(bridge.storage))
          }
        }
      } else {
        Divider()
        HStack {
          Text(summary.kind.native ? L("Gerenciado pelo macOS") : "FSKit")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button(L("Copiar caminho local")) { model.copyLocation(id) }.controlSize(.small)
        }
        if summary.kind.native, let check = model.shareChecks[id] {
          Divider()
          ShareCheckView(model: model, summary: summary, check: check)
        }
      }
      if let error = model.issues[id] { Text(error).font(.caption).foregroundStyle(.orange) }
      if let job = model.copies[id] { CopyProgress(model: model, job: job) }
      if let alert = model.alert {
        HStack {
          Text(alert).font(.caption)
          Spacer()
          icon("xmark", L("Dispensar")) { model.alert = nil }
        }
      }
    }.padding(16).frame(width: 368)
  }
}

private struct VolumeActivity: View {
  @ObservedObject var model: Manager
  let id: UUID
  let storage: Storage
  @State var sample: VolumeDetails.Activity?
  @State private var revision = 0

  private func refresh(_ request: Int) async {
    let latest = try? await storage.displayStatistics { @MainActor health in
      guard !Task.isCancelled, request == revision, model.bridges[id]?.storage === storage else {
        return
      }
      sample = .busy(health)
    }
    guard let latest, !Task.isCancelled, request == revision, model.bridges[id]?.storage === storage
    else { return }
    sample = .complete(latest)
  }

  private var reload: some View {
    icon("arrow.clockwise", L("Atualizar contadores")) { revision &+= 1 }
  }

  private func metric(_ title: String, value: String) -> some View {
    HStack {
      Text(title).foregroundStyle(.secondary)
      Spacer()
      Text(value).fontWeight(.medium)
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 11) {
      if case .busy(let health) = sample {
        HStack {
          Label(L("Conexão em uso"), systemImage: "arrow.up.arrow.down")
          Spacer()
          reload
        }
        Divider()
        metric(L("Requisições concluídas"), value: health.requests.formatted())
        metric(
          L("Recebidos pela conexão"),
          value: ByteCountFormatter.string(fromByteCount: health.downloaded, countStyle: .file))
        metric(
          L("Enviados pela conexão"),
          value: ByteCountFormatter.string(fromByteCount: health.uploaded, countStyle: .file))
        Text(
          L(
            "Os valores incluem apenas operações concluídas. Os demais contadores aparecerão quando a conexão estiver livre."
          )
        )
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Divider()
      } else if case .complete(let s) = sample {
        HStack {
          Circle().fill(s.connected ? Color.teal : Color.secondary).frame(width: 8, height: 8)
          Text(
            s.streaming ? L("Lendo arquivo") : s.connected ? L("Sessão aberta") : L("Sob demanda"))
          Spacer()
          icon("moon", L("Liberar memória e fechar sessão ociosa")) {
            guard model.bridges[id]?.storage === storage else { return }
            storage.resetSession()
            revision &+= 1
          }.disabled(
            s.streaming || model.working[id] != nil || model.transfers[id] != nil
              || model.copies[id] != nil || (!s.connected && s.entries == 0))
          reload
        }
        Divider()
        metric(
          L("Dados lidos"),
          value: ByteCountFormatter.string(fromByteCount: s.bytes, countStyle: .file))
        metric(L("Requisições"), value: s.requests.formatted())
        metric(L("Itens em memória"), value: s.entries.formatted())
        metric(L("Listagens em cache usadas"), value: s.listingHits.formatted())
        metric(
          L("Acertos em RAM / SSD"),
          value: "\(s.memoryHits.formatted()) / \(s.diskHits.formatted())")
        Text(L("Desde a montagem. Atualize para ver os valores atuais.")).font(.caption)
          .foregroundStyle(.secondary)
        Divider()
        let bytes = { (n: Int) in
          ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .memory)
        }
        metric(
          L("RAM deste volume / limite"), value: "\(bytes(s.volumeBytes)) / \(bytes(s.volumeLimit))"
        )
        metric(L("Limite de antecipação"), value: bytes(s.readAheadLimit))
        if s.powerSaving {
          Label(L("Economia de energia ativa"), systemImage: "leaf").font(.caption)
        }
        if s.memoryPressure {
          Label(L("Pressão de memória"), systemImage: "memorychip").font(.caption)
        }
        Text(L("Blocos de leitura · todos os volumes")).font(.caption).foregroundStyle(.secondary)
        metric(L("RAM em uso / limite"), value: "\(bytes(s.cachedBytes)) / \(bytes(s.budgetBytes))")
        metric(L("Pico em RAM / SSD em uso"), value: "\(bytes(s.peakBytes)) / \(bytes(s.ssdBytes))")
        Divider()
      }
      HStack {
        Button(L("Copiar caminho local")) { model.copyLocation(id) }
        Spacer()
        Button(L("Reconectar")) {
          Task {
            await model.reconnect(id)
            revision &+= 1
          }
        }.disabled(
          model.working[id] != nil || model.transfers[id] != nil || model.copies[id] != nil)
      }
    }.monospacedDigit()
      .task(id: revision) { [revision] in await refresh(revision) }
  }
}

private struct DirectoryBrowser: View {
  @ObservedObject var model: Manager
  let id: UUID
  let bridge: Bridge
  private struct Query: Hashable {
    var path = [String]()
    var term = ""
    var offset = 0
    var reload = 0
    var entireDisk = false
    var filter = SearchFilter()
    var searchingIndex: Bool {
      entireDisk && (filter.active || !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
  }
  @State private var request = Query()
  @State private var object: (path: String, entry: Entry)?
  @State private var lockInfo: (path: String, entry: Entry)?
  @State private var incomplete = false
  @State private var historyPath: String?
  @State private var comparing = false
  @State private var loaded: Query?
  @State private var result: SearchPage?
  @State private var error: String?
  var directory: String { request.path.joined(separator: "/") }
  var body: some View {
    if comparing {
      FolderCompareView(model: model, left: .remote(bridge.storage, directory)) {
        comparing = false
      }
    } else if incomplete {
      IncompleteTransfers(model: model, storage: bridge.storage) { incomplete = false }
    } else if let lockInfo {
      DAVLockView(model: model, id: id, bridge: bridge, path: lockInfo.path, entry: lockInfo.entry)
      {
        self.lockInfo = nil
      }
    } else if let object {
      S3ClassDetails(model: model, storage: bridge.storage, path: object.path, entry: object.entry)
      {
        self.object = nil
      }
    } else if let historyPath {
      S3HistoryView(model: model, storage: bridge.storage, initialPath: historyPath) {
        self.historyPath = nil
      }
    } else {
      browser
    }
  }
  private var browser: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        icon("arrow.up", L("Pasta superior")) {
          request = Query(path: Array(request.path.dropLast()))
        }.disabled(request.path.isEmpty)
        Text(directory.isEmpty ? "/" : directory).lineLimit(1).truncationMode(.head)
        Spacer()
        if loaded == request, let count = result?.total,
          request.searchingIndex || (!request.filter.active && request.term.isEmpty)
        {
          Text(count.formatted()).foregroundStyle(.secondary)
        }
        if !bridge.isLocal {
          icon("arrow.down.doc", L("Simular com itens do Finder…")) {
            model.showLocalDrop(id: id, bridge: bridge, directory: directory)
          }
        }
        if !bridge.isLocal, let operation = bridge.storage.profile.batchNameOperation {
          let copy = operation == .duplicateS3
          icon(
            copy ? "doc.on.doc" : "pencil.and.list.clipboard",
            copy ? L("Duplicar em lote no S3…") : L("Renomear em lote…")
          ) {
            model.showBatchNames(id: id, bridge: bridge, directory: directory)
          }.disabled(model.working[id] != nil || model.copies[id] != nil)
        }
        if !bridge.isLocal && bridge.storage.profile.canWrite {
          icon("archivebox", L("Enviar pacote do Mac…")) {
            let destination = directory
            Task {
              if await model.sendMacArchive(id, to: destination), directory == destination {
                request.reload += 1
              }
            }
          }.disabled(model.working[id] != nil || model.copies[id] != nil)
        }
        icon("rectangle.split.2x1", L("Comparar pastas")) { comparing = true }
        if bridge.storage.offersGoogleDriveCopy,
          let summary = model.profiles.first(where: { $0.id == id })
        {
          icon("arrow.up.doc", L("Cópia no Google Drive…")) { model.showGoogleDriveCopy(summary) }
          .disabled(model.updates.staging)
        }
        if bridge.storage.offersOneDriveCopy,
          let summary = model.profiles.first(where: { $0.id == id })
        {
          icon("arrow.up.doc", L("Cópia no OneDrive…")) { model.showOneDriveCopy(summary) }
          .disabled(model.updates.staging)
        }
        if bridge.storage.profile.offersDropboxCopy,
          let summary = model.profiles.first(where: { $0.id == id })
        {
          icon("arrow.up.doc", L("Enviar cópia à raiz do Dropbox…")) {
            model.showDropboxCopy(summary)
          }
          .disabled(model.updates.staging)
        }
        if bridge.storage.profile.kind == .s3 {
          icon("tray.full", L("Envios multipart")) { incomplete = true }
          icon("clock.arrow.circlepath", L("Ver versões de um caminho…")) {
            let dialog = NSAlert()
            dialog.messageText = L("Ver versões de um caminho…")
            dialog.informativeText = L(
              "Digite o caminho relativo completo, inclusive para arquivos já excluídos.")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            field.stringValue = directory.isEmpty ? request.term : directory + "/" + request.term
            field.placeholderString = L("pasta/arquivo.ext")
            dialog.accessoryView = field
            dialog.window.initialFirstResponder = field
            dialog.addButton(withTitle: L("Versões no S3"))
            dialog.addButton(withTitle: L("Cancelar"))
            if dialog.runModal() == .alertFirstButtonReturn { historyPath = field.stringValue }
          }
        }
        if !bridge.isLocal {
          icon("arrow.clockwise", L("Atualizar pasta")) {
            bridge.storage.refresh()
            request.reload += 1
          }
        }
      }
      TextField(
        request.entireDisk ? L("Buscar nome, extensão ou caminho") : L("Buscar nesta pasta"),
        text: Binding(
          get: { request.term },
          set: {
            request.term = $0
            request.offset = 0
          })
      )
      .textFieldStyle(.roundedBorder)
      SearchFilterControl(
        filter: Binding(
          get: { request.filter },
          set: {
            request.filter = $0; request.offset = 0
          }))
      if bridge.isLocal {
        HStack {
          Toggle(
            L("Todo o disco"),
            isOn: Binding(
              get: { request.entireDisk },
              set: {
                request.entireDisk = $0
                request.offset = 0
              }))
          Spacer()
          Text(L("Índice de ") + bridge.openedAt.formatted(date: .abbreviated, time: .shortened))
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if let error {
        Text(error).foregroundStyle(.orange)
      } else if loaded == request, let result {
        if result.entries.isEmpty { Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary) }
        ScrollView {
          LazyVStack(spacing: 2) {
            ForEach(result.rows(in: directory)) { hit in row(hit) }
          }
        }.frame(height: 228).id(request)
        if request.offset > 0 || result.more {
          HStack {
            Button(L("Anterior")) { request.offset = max(0, request.offset - 60) }.disabled(
              request.offset == 0)
            Spacer()
            Text("\(request.offset+1)–\(request.offset+result.entries.count)").font(.caption)
              .monospacedDigit()
            Spacer()
            Button(L("Próxima")) { request.offset += 60 }.disabled(!result.more)
          }.controlSize(.small)
        }
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: 228)
      }
    }.task(id: request) { [request] in
      error = nil
      result = nil
      do {
        if !request.term.isEmpty || !request.filter.fileExtension.isEmpty {
          try await Task.sleep(for: .milliseconds(160))
        }
        let page: SearchPage
        if request.searchingIndex {
          page = try await bridge.searchIndex(
            request.term, skip: request.offset, filter: request.filter)
        } else {
          page = try await bridge.search(
            request.path.joined(separator: "/"), query: request.term, skip: request.offset,
            filter: request.filter)
        }
        try Task.checkCancellation()
        guard self.request == request else { return }
        if request.offset > 0 && page.entries.isEmpty {
          self.request.offset = 0
          return
        }
        loaded = request
        result = page
      } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
  }
  func row(_ hit: SearchPage.Hit) -> some View {
    let item = hit.item
    let path = hit.id
    return HStack(spacing: 6) {
      Button {
        if item.directory {
          request = Query(path: path.remoteParts)
        } else {
          reveal(path)
        }
      } label: {
        HStack {
          Image(systemName: item.directory ? "folder.fill" : "doc").foregroundStyle(
            item.directory ? Color.teal : .secondary
          ).frame(width: 17)
          VStack(alignment: .leading, spacing: 0) {
            Text(item.name).lineLimit(1).truncationMode(.middle)
            if request.searchingIndex {
              Text("/" + hit.parent).font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            }
          }
          Spacer()
          if !item.directory {
            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)).font(
              .caption
            ).foregroundStyle(.secondary)
          }
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help(path)
        .contextMenu {
          if item.directory {
            Button(L("Salvar pasta offline…")) { model.copyOffline(id, source: path, folder: true) }
              .disabled(model.copies[id] != nil || model.working[id] != nil)
            let pinned = model.favorites(id).contains(path)
            Button(pinned ? L("Remover dos favoritos") : L("Adicionar aos favoritos")) {
              model.pin(id, path: path, enabled: !pinned)
            }
          }
          if bridge.storage.profile.kind == .s3, !item.directory, item.versioned,
            S3Trash.original(path) == nil
          {
            let sameService = model.bucketTargets(from: id)
            if !sameService.isEmpty {
              Menu(L("Copiar entre buckets")) {
                ForEach(sameService) { target in
                  Button(target.name) {
                    model.copyBetweenBuckets(id, path: path, entry: item, to: target)
                  }.disabled(
                    model.working[target.id] != nil || model.copies[target.id] != nil
                      || model.transfers[target.id] != nil)
                }
              }.disabled(
                model.working[id] != nil || model.copies[id] != nil || model.transfers[id] != nil)
            }
          }
          let outputs = model.deliveryTargets(from: id)
          if !outputs.isEmpty {
            Menu(L("Copiar para S3")) {
              ForEach(outputs) { target in
                Button(target.name) {
                  model.deliver(id, path: path, folder: item.directory, to: target)
                }
                .disabled(
                  model.working[target.id] != nil || model.copies[target.id] != nil
                    || model.transfers[target.id] != nil)
              }
            }.disabled(
              model.working[id] != nil || model.copies[id] != nil || model.transfers[id] != nil)
          }
          Button(L("Mostrar no Finder")) { reveal(path) }
          Button(L("Copiar caminho local")) { reveal(path, copy: true) }
          Button(L("Copiar caminho relativo")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
          }
          if !item.directory {
            Divider()
            if bridge.storage.profile.kind == .dav {
              Button(L("Conferir bloqueio WebDAV…")) { lockInfo = (path, item) }
            }
            Button(L("Salvar cópia offline…")) { model.copyOffline(id, source: path) }
              .disabled(model.copies[id] != nil || model.working[id] != nil)
            if bridge.storage.profile.kind.web, item.versioned {
              Button(L("Salvar em dois destinos…")) {
                model.choosePair(id, path: path, entry: item)
              }
              .disabled(model.copies[id] != nil || model.working[id] != nil)
            }
            if bridge.storage.profile.kind == .dav, !bridge.isLocal,
              bridge.storage.profile.canWrite,
              item.versioned, S3Trash.original(path) != nil || S3Trash.destination(path) != nil
            {
              Button(
                S3Trash.original(path) != nil
                  ? L("Restaurar cópia no WebDAV…") : L("Mover para a lixeira do WebDAV…")
              ) {
                model.recycleOnServer(id, path: path, entry: item) { request.reload += 1 }
              }.disabled(
                model.working[id] != nil || model.copies[id] != nil || model.transfers[id] != nil)
            }
            if bridge.storage.profile.kind == .s3 {
              Button(L("Versões no S3")) { historyPath = path }
              Button(L("Armazenamento no S3")) { object = (path, item) }.disabled(!item.versioned)
              if !bridge.isLocal && bridge.storage.profile.canWrite && item.versioned {
                if S3Trash.original(path) != nil || S3Trash.destination(path) != nil {
                  Button(
                    S3Trash.original(path) != nil
                      ? L("Restaurar cópia no S3…") : L("Mover para a lixeira do S3…")
                  ) {
                    model.recycleOnServer(id, path: path, entry: item) { request.reload += 1 }
                  }.disabled(
                    model.working[id] != nil || model.copies[id] != nil
                      || model.transfers[id] != nil)
                }
                Button(L("Copiar no S3…")) {
                  model.copyOnServer(id, path: path, entry: item)
                }.disabled(model.working[id] != nil || model.copies[id] != nil)
              }
              Button(L("Copiar link S3 por 15 minutos…")) {
                model.presign(Summary(bridge.storage.profile), source: path)
              }.disabled(model.working[id] != nil)
            }
          }
        }
      if !item.directory {
        icon("arrow.down.circle", L("Salvar cópia offline…")) {
          model.copyOffline(id, source: path)
        }
        .disabled(model.copies[id] != nil || model.working[id] != nil)
      } else {
        icon("folder", L("Mostrar no Finder")) { reveal(path) }
      }
    }.frame(height: 30)
  }
  func reveal(_ path: String, copy: Bool = false) {
    Task {
      do {
        let relative = try await bridge.finderPath(path)
        guard let root = model.mounts[id], model.bridges[id] === bridge else { return }
        let url = root.appendingPathComponent(relative)
        if copy {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(url.path, forType: .string)
        } else {
          NSWorkspace.shared.activateFileViewerSelecting([url])
        }
      } catch { model.alert = error.localizedDescription }
    }
  }
}
