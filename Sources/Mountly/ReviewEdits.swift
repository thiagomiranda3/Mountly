import MountCore
import SwiftUI

extension Manager {
  func showDisk(_ id: UUID) {
    NSWorkspace.shared.open(EditSession.directory(id))
  }
  func trashDisk(_ id: UUID) {
    func ready() -> Bool {
      mounts[id] == nil && canReviewPending(id) && unconfirmed[id] == nil && EditSession.exists(id)
    }
    guard ready() else { return }
    let dialog = NSAlert()
    dialog.alertStyle = .warning
    dialog.messageText = L("Mover disco de edição para o Lixo?")
    dialog.informativeText = L(
      "Isso inclui originais, versões recebidas e edições locais ainda não enviadas. Guarde uma cópia antes de continuar. O servidor não será alterado."
    )
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Mover para o Lixo"))
    guard dialog.runModal() == .alertSecondButtonReturn, ready() else { return }
    let phase = L("Conferindo o volume…")
    working[id] = phase
    Task {
      defer { if working[id] == phase { working[id] = nil } }
      do {
        try await EditSession.trash(id)
      } catch { alert = error.localizedDescription }
    }
  }

  func publish(
    _ session: EditSession, id: UUID, changes: [EditSession.Change],
    checkedOriginal: Bool = false
  ) async -> [String] {
    guard bridges[id]?.edits === session, working[id] == nil, copies[id] == nil, !changes.isEmpty
    else { return [] }
    var sent = [String]()
    defer {
      working[id] = nil
      refreshPending(id)
    }
    do {
      for (i, change) in changes.enumerated() {
        guard bridges[id]?.edits === session else { break }
        guard !checkedOriginal || canCheckOriginal(id) else {
          throw Failure(L("Pause o envio automático antes de conferir o original."))
        }
        working[id] = L("Enviando ") + "\(i+1)/\(changes.count)"
        try await sendingEdit(id, path: change.path, size: change.bytes) { report in
          try await session.publish(change, progress: report)
        }
        sent.append(change.path)
        remember(L("Enviado · ") + change.path)
      }
      if sent.count == changes.count { remember(L("Envio verificado no servidor.")) }
    } catch {
      alert = error.localizedDescription
      remember(L("Falha na cópia · ") + changes[sent.count].path)
      notify("Mountly", L("Um envio falhou. Consulte as pendências."))
    }
    return sent
  }
}

struct ReviewEdits: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  @State var changes = [EditSession.Change]()
  @State var page = 0
  @State var requestedList: OfflineSelectionReference?
  @State private var draftList = false
  @State private var lockInfo: (path: String, entry: Entry)?
  @State private var draftListChanged = false
  @State private var comparison: Task<Void, Never>?
  @State var selection = Set<String>()
  @State var reference = ReferenceChoice.current
  @State var checksum = ""
  @State private var approvedWithReference = false
  private var canSubmit: Bool {
    !busy && reference.accepts(selection.count, input: checksum)
      && (reference == .current || model.canCheckOriginal(id))
  }
  @State private var status: String?
  @State private var scanning = false
  @State private var listing: UUID?
  @State private var confirm = false
  @State private var approved = [EditSession.Change]()
  private var occupied: Bool { scanning || model.working[id] != nil || model.copies[id] != nil }
  private var busy: Bool { occupied || listing != nil }
  private func selectedEdit() async throws -> String? {
    guard !busy else { return nil }
    scanning = true
    defer { scanning = false }
    let origin = try CopyOrigin(model, id: id)
    guard origin.bridge.edits === session, let chosen = try await model.choosePath(origin.mount)
    else { return nil }
    let path = try await origin.bridge.remotePath(chosen)
    try origin.requireMounted(model)
    guard origin.bridge.edits === session else { return nil }
    return path
  }

  private func requestList() {
    guard !busy, comparison == nil, page == 0, model.bridges[id]?.edits === session else { return }
    status = nil
    listing = UUID()
  }

  private func showList(_ token: UUID) async {
    guard listing == token, page == 0 else { return }
    defer { if listing == token { listing = nil } }
    do {
      let rows = try await session.previewChanges()
      guard !Task.isCancelled, listing == token, page == 0, model.bridges[id]?.edits === session
      else { return }
      changes = rows
      selection.removeAll()
      status = rows.isEmpty ? L("Nenhuma alteração detectada.") : nil
    } catch {
      guard !Task.isCancelled, listing == token, page == 0, model.bridges[id]?.edits === session
      else { return }
      changes = []
      selection.removeAll()
      status = error.localizedDescription
    }
  }

  private func refresh(_ selected: String? = nil, exact: Bool = false) async {
    guard !busy, model.bridges[id]?.edits === session else { return }
    scanning = true
    defer { scanning = false }
    do {
      changes = try await session.review(
        only: selected, compareContent: exact, metadataOnly: !exact)
      selection.removeAll()
      status =
        changes.isEmpty ? L("Nenhuma alteração detectada.") : exact ? L("Conteúdo comparado.") : nil
    } catch is CancellationError {
      changes = []
      selection.removeAll()
      status = L("Comparação cancelada.")
    } catch {
      changes = []
      selection.removeAll()
      status = error.localizedDescription
    }
  }
  private func reviewSelected() {
    guard canSubmit, model.bridges[id]?.edits === session else { return }
    let chosen = changes.filter { selection.contains($0.path) }
    guard chosen.count == selection.count else { return }
    let requested = reference
    let input = checksum
    scanning = true
    approved = []
    status = nil
    comparison = Task {
      defer {
        scanning = false
        comparison = nil
      }
      do {
        try Task.checkCancellation()
        let source = try requested.choose(input)
        try Task.checkCancellation()
        guard model.bridges[id]?.edits === session else { return }
        let snapshot: [EditSession.Change]
        if let source {
          guard model.canCheckOriginal(id) else { return }
          snapshot = try await session.bindForReview(chosen, against: source)
        } else {
          snapshot = try await session.bindForReview(chosen)
        }
        try Task.checkCancellation()
        guard model.bridges[id]?.edits === session, !snapshot.isEmpty,
          requested == reference, input == checksum,
          source == nil || model.canCheckOriginal(id)
        else { return }
        approvedWithReference = source != nil
        approved = snapshot
        confirm = true
      } catch is CancellationError {
        status = L("Comparação cancelada.")
      } catch {
        status = error.localizedDescription
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if model.bridges[id]?.legacyEditingDisk == true {
        Label(
          L(
            "No exFAT, pastas grandes podem parecer incompletas. Preserve a origem. Em “Uso offline”, prepare o disco inteiro e use “Comparar conteúdo”. Depois, ejete pelo Mountly e escolha “Verificar formato do disco…” no menu da conexão."
          ),
          systemImage: "exclamationmark.triangle"
        ).font(.caption).fixedSize(horizontal: false, vertical: true)
      }
      AutomaticControls(model: model, id: id).font(.caption).controlSize(.small).disabled(busy)
      Picker("", selection: $page) {
        Text(L("Alterações")).tag(0)
        Text(L("Servidor")).tag(1)
        Text(L("Uso offline")).tag(2)
        Text(L("Buscar")).tag(3)
      }.pickerStyle(.segmented).labelsHidden().disabled(scanning)
      if let job = model.uploads[id]?.values.first {
        UploadDetails(job: job)
      }
      if page == 1 {
        ServerReview(model: model, id: id, session: session)
      } else if page == 2 {
        OfflinePane(model: model, id: id, session: session, requestedList: requestedList) {
          page = 0
          comparison = Task {
            await refresh(exact: true)
            comparison = nil
          }
        }.id(ObjectIdentifier(session)).disabled(scanning)
      } else if page == 3 {
        EditSearchView(model: model, id: id, session: session).id(ObjectIdentifier(session))
      } else if let lockInfo, let bridge = model.bridges[id], bridge.edits === session {
        DAVLockView(
          model: model, id: id, bridge: bridge, path: lockInfo.path, entry: lockInfo.entry
        ) {
          self.lockInfo = nil
        }
      } else {
        review
      }
    }
    .onAppear { if changes.isEmpty { requestList() } }
    .task(id: listing) { [listing] in
      if let listing { await showList(listing) }
    }
    .onChange(of: page) { previous, current in
      if current != 2 { requestedList = nil }
      if current != 0 {
        lockInfo = nil
        listing = nil
      } else if previous == 1 || (changes.isEmpty && status == nil) {
        requestList()
      }
    }
    .onChange(of: selection) { _, _ in checksum = "" }
    .onDisappear {
      listing = nil
      comparison?.cancel()
    }
  }
  private var review: some View {
    VStack(alignment: .leading, spacing: 10) {
      let snapshot = session.drafts.review
      let events = snapshot.paths
      if snapshot.massChanges {
        Text(L("Envio pausado. Revise o disco inteiro. A lista inclui até 512 caminhos."))
          .font(.caption).foregroundStyle(.orange)
      }
      if !events.isEmpty || snapshot.needsReview {
        DisclosureGroup(
          L("Fila para revisão") + " · " + String(events.count), isExpanded: $draftList
        ) {
          if draftListChanged {
            Text(L("A fila mudou. Confira os avisos mais recentes.")).foregroundStyle(.orange)
          }
          ScrollView {
            LazyVStack(alignment: .leading) {
              ForEach(events.keys.sorted(), id: \.self) { path in Text(path).lineLimit(1).help(path)
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }.frame(maxHeight: 70)
          Button(L("Marcar avisos como vistos")) {
            guard model.bridges[id]?.edits === session else { return }
            model.runPendingAction(id, status: L("Atualizando avisos…")) {
              guard model.bridges[id]?.edits === session else { return }
              let cleared = try await session.drafts.markReviewed(snapshot)
              guard model.bridges[id]?.edits === session else { return }
              draftListChanged = !cleared
              if cleared { draftList = false }
            }
          }.disabled(busy)
        }.font(.caption)
          .onChange(of: draftList) { _, _ in draftListChanged = false }
      }
      Text(
        model.automatic[id]?.historyOnly == false
          ? L(
            "O envio automático acompanha novas gravações. Pausar ou ejetar deixa a fila no Mac para revisão manual. Retomar acompanha apenas eventos futuros."
          )
          : L(
            "As edições ficam neste Mac após ejetar. Selecione o que deseja enviar. Renomear cria uma nova cópia no servidor."
          )
      ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        if listing != nil {
          ProgressView().controlSize(.small).accessibilityLabel(L("Revisar alterações"))
          Button(L("Cancelar")) {
            listing = nil
            if changes.isEmpty { status = L("Revisão cancelada.") }
          }
        } else {
          Button(L("Revisar alterações")) { requestList() }.disabled(busy)
        }
        Spacer()
        Button(L("Escolher arquivo…")) {
          guard comparison == nil else { return }
          listing = nil
          comparison = Task {
            defer { comparison = nil }
            do {
              guard let path = try await selectedEdit() else { return }
              try Task.checkCancellation()
              await refresh(path)
            } catch is CancellationError {} catch { model.alert = error.localizedDescription }
          }
        }.disabled(occupied)
      }
      if !changes.isEmpty {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(changes) { change in
              Toggle(
                isOn: Binding(
                  get: { selection.contains(change.path) },
                  set: { on in
                    if on { selection.insert(change.path) } else { selection.remove(change.path) }
                  })
              ) {
                VStack(alignment: .leading, spacing: 3) {
                  Text(change.path).lineLimit(1).truncationMode(.middle).help(change.path)
                  if !change.metadata.isEmpty {
                    Text(change.metadata.uploadWarning).font(.caption).foregroundStyle(.orange)
                      .fixedSize(horizontal: false, vertical: true)
                    Button(L("Salvar pacote do Mac…")) {
                      model.saveMacArchive(id, change: change, session: session)
                    }.buttonStyle(.link).font(.caption).disabled(busy)
                  }
                  Text(
                    (change.isNew ? L("Novo") : L("Substituir")) + " · "
                      + ByteCountFormatter.string(fromByteCount: change.bytes, countStyle: .file)
                  ).foregroundStyle(change.isNew ? Color.secondary : Color.orange).font(.caption)
                }
              }.contextMenu {
                if let previous = change.previous, model.bridges[id]?.storage.profile.kind == .dav {
                  Button(L("Conferir bloqueio WebDAV…")) { lockInfo = (change.path, previous) }
                }
                Button(L("Salvar pacote do Mac…")) {
                  model.saveMacArchive(id, change: change, session: session)
                }.disabled(busy)
              }
            }
          }
        }.frame(maxHeight: 176).fixedSize(horizontal: false, vertical: true).disabled(busy)
        ReferenceControls(
          mode: $reference, checksum: $checksum, count: selection.count,
          canCheck: model.canCheckOriginal(id)
        ).disabled(busy)
        HStack {
          Button(selection.count == changes.count ? L("Desmarcar") : L("Todos")) {
            selection = selection.count == changes.count ? [] : Set(changes.map(\.path))
          }.controlSize(.small).disabled(busy)
          Text(String(selection.count) + " / " + String(changes.count)).font(.caption)
          Spacer()
          Button(reference == .current ? L("Enviar selecionados…") : L("Conferir e enviar…")) {
            reviewSelected()
          }.buttonStyle(.borderedProminent).disabled(!canSubmit)
        }
      }
      if let working = model.working[id] {
        Text(working)
      } else if scanning {
        HStack {
          ProgressView().controlSize(.small)
          if let comparison {
            Text(L("Comparando conteúdo…"))
            Spacer()
            Button(L("Cancelar")) { comparison.cancel() }
          }
        }
      } else if let status {
        Text(status).font(.callout)
      }
      Text(
        L("A lista inicial usa tamanho e data. Se faltar uma edição, escolha o arquivo manualmente.")
      ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      HStack {
        Button(L("Copiar caminho local")) { model.copyLocation(id) }
        Spacer()
        Button(L("Dados do disco")) { model.showDisk(id) }
      }
    }
    .confirmationDialog(L("Enviar os arquivos selecionados?"), isPresented: $confirm) {
      Button(L("Enviar")) {
        let publishing = approved
        let checked = approvedWithReference
        approved = []
        Task {
          let sent = await model.publish(
            session, id: id, changes: publishing, checkedOriginal: checked)
          selection.subtract(sent)
          let done = Set(sent)
          changes.removeAll { done.contains($0.path) }
          status =
            sent.count == publishing.count
            ? L("Envio verificado no servidor.") : L("Envio interrompido. Revise as pendências.")
        }
      }
      Button(L("Cancelar"), role: .cancel) { approved = [] }
    } message: {
      let metadata = approved.reduce(MacMetadata()) {
        $0.union($1.metadata)
      }
      Text(
        (approvedWithReference ? L("O conteúdo selecionado corresponde à referência.") + "\n" : "")
          + L(
            "Feche os arquivos antes de enviar. Os itens marcados como Substituir serão atualizados no servidor. Exclusões ficam apenas no Mac."
          ) + (metadata.isEmpty ? "" : "\n" + metadata.uploadWarning))
    }
  }
}

struct OfflinePane: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  @State var plan: EditSession.OfflinePlan?
  @State private var error: String?
  @State var selection: Set<String>?
  @State var saved: SavedOfflineSelection?
  @State var requestedList: OfflineSelectionReference?
  @State private var showingLists = false
  @State private var choosing = false
  @State private var checking = false
  @State private var auditing = false
  @State private var exporting = false
  @State private var retry = 0
  private struct PlanKey: Equatable {
    let selection: Set<String>?
    let suspended: Bool
    let retry: Int
  }
  let compare: () -> Void
  private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
  private var busy: Bool { model.working[id] != nil || model.copies[id] != nil }
  private func useSaved(_ item: SavedOfflineSelection, _ paths: Set<String>) {
    // A different list can contain the very same paths. Clearing the plan
    // must also restart its task in that case.
    plan = nil
    selection = paths
    saved = item
    requestedList = nil
    retry &+= 1
  }
  @ViewBuilder private var selectionControls: some View {
    if selection != nil {
      if let saved {
        Label {
          Text(verbatim: saved.name).lineLimit(2).truncationMode(.middle).help(saved.name)
        } icon: {
          Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor)
        }
        .font(.headline)
      }
      HStack {
        Label(L("Seleção") + " · " + (selection?.count ?? 0).formatted(), systemImage: "checklist")
        Spacer()
        Button(L("Alterar")) { choosing = true }
        Button(L("Todo o disco")) {
          self.plan = nil
          saved = nil
          selection = nil
        }
      }.disabled(busy)
    } else {
      Button(L("Escolher arquivos e pastas…")) { choosing = true }.disabled(busy)
    }
    Button {
      showingLists = true
    } label: {
      Label(
        selection == nil ? L("Seleções salvas…") : L("Salvar ou abrir seleção…"),
        systemImage: "bookmark")
    }.buttonStyle(.link).disabled(busy)
    ListCheckSection(model: model, id: id, session: session, current: saved, use: useSaved)
      .id(saved?.id)
      .disabled(busy)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if requestedList != nil {
        if let error {
          Text(error).foregroundStyle(.orange)
          Button(L("Recarregar")) { retry &+= 1 }.disabled(busy)
          Button(L("Voltar a Uso offline")) {
            requestedList = nil
            retry &+= 1
          }
        } else {
          ProgressView(L("Abrindo lista salva…")).controlSize(.small)
        }
      } else if showingLists {
        OfflineSelectionsPane(
          model: model, id: id, session: session, selection: selection,
          dismiss: { showingLists = false },
          choose: {
            showingLists = false; choosing = true
          },
          apply: { item, paths in
            useSaved(item, paths)
            showingLists = false
          },
          removed: { item in
            if saved?.id == item.id { saved = nil }
          })
      } else if exporting, let plan {
        OfflineOriginalOffer(
          model: model, id: id, session: session, selection: selection,
          name: saved?.name, plan: plan
        ) { exporting = false }
      } else if auditing, let plan {
        OfflineAuditPane(model: model, id: id, session: session, selection: selection, plan: plan) {
          auditing = false
        }
      } else if checking, let selection {
        OfflineVersionPane(model: model, id: id, session: session, selection: selection) {
          checking = false
        }
      } else if choosing, let bridge = model.bridges[id] {
        OfflinePicker(bridge: bridge, selected: selection ?? [], cancel: { choosing = false }) {
          if selection != $0 {
            plan = nil
            saved = nil
          }
          selection = $0
          choosing = false
        }
      } else if let error {
        Text(error).foregroundStyle(.orange)
        selectionControls
        Button(L("Recarregar")) { retry &+= 1 }.disabled(busy)
      } else if let copy = model.copies[id] {
        if copy.preparingOffline {
          Label(L("Preparando disco…"), systemImage: "arrow.down.circle")
          Text(L("Ao cancelar, os lotes concluídos ficam no Mac.")).font(.callout)
        } else {
          Label(copy.path, systemImage: "arrow.down.circle")
            .lineLimit(1).truncationMode(.middle).help(copy.path)
        }
      } else if let plan {
        if selection != nil {
          selectionControls
          Button(L("Conferir versões no servidor…")) { checking = true }.disabled(busy)
        }
        if plan.ready && selection != nil {
          Label(L("Originais selecionados no Mac"), systemImage: "checkmark.circle.fill")
            .foregroundStyle(.teal)
          Text(
            L(
              "A seleção usa os caminhos do índice inicial. Se moveu arquivos no disco, prepare todo o disco antes de ficar offline."
            )
          )
          .font(.caption)
        } else if plan.ready {
          Label(L("Disponível offline"), systemImage: "checkmark.circle.fill").foregroundStyle(
            .teal)
          Text(
            L(
              "Você pode ejetar e remontar este disco sem internet. Conecte-se para enviar as alterações."
            ))
          Divider()
          Text(
            L(
              "A comparação lê os arquivos locais e detecta edições mesmo quando o tamanho e a data não mudam."
            ))
          Button(L("Comparar conteúdo")) { compare() }.disabled(busy)
          selectionControls
        } else {
          Label(L("Preparar disco para uso offline"), systemImage: "internaldrive")
            .font(.headline)
          if selection == nil {
            Text(
              L(
                "Guarde neste Mac os originais de todo o disco para trabalhar sem internet. A cópia ocupa espaço até você remover o disco de edição."
              ))
            selectionControls
          } else {
            Text(
              L(
                "A seleção usa os caminhos do índice inicial. Se moveu arquivos no disco, prepare todo o disco antes de ficar offline."
              )
            )
            .font(.caption)
          }
          Divider()
          HStack {
            Text(L("Arquivos para baixar"))
            Spacer()
            Text(plan.count.formatted()).monospacedDigit()
          }
          HStack {
            Text(L("Dados para baixar"))
            Spacer()
            Text(size(plan.bytes)).fontWeight(.medium)
          }
          if let available = plan.available {
            HStack {
              Text(L("Espaço livre no Mac"))
              Spacer()
              Text(size(available))
            }.foregroundStyle(.secondary)
          }
          if !plan.fits { Text(L("Espaço insuficiente no Mac.")).foregroundStyle(.orange) }
          Button(L("Baixar para uso offline")) {
            model.prepareOffline(session, id: id, selection: selection)
          }
          .buttonStyle(.borderedProminent).disabled(busy || !plan.fits)
        }
        if plan.ready {
          if plan.storedCount > 0 {
            Button(L("Conferir originais no Mac…")) { auditing = true }.disabled(busy)
          }
          Button(L("Salvar originais em pasta…")) { exporting = true }.disabled(busy)
        }
      } else {
        HStack {
          ProgressView().controlSize(.small)
          if !busy { Text(L("Calculando espaço…")).foregroundStyle(.secondary) }
        }
        if !busy { selectionControls }
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
    .onChange(of: model.listChecks[id]?.preparedAt) { _, date in
      if date != nil { retry &+= 1 }
    }
    .task(
      id: PlanKey(
        selection: selection,
        suspended: busy || choosing || checking || showingLists || auditing || exporting,
        retry: retry)
    )
    { [selection] in
      guard !choosing, !checking, !showingLists, !auditing, !exporting else { return }
      guard !busy else {
        plan = nil
        return
      }
      error = nil
      do {
        if let requestedList {
          let (item, paths) = try await model.openCheckedList(
            requestedList, id: id, session: session)
          useSaved(item, paths)
          return
        }
        let estimate = try await session.offlinePlan(selection: selection)
        try Task.checkCancellation()
        plan = estimate
      } catch {
        guard !Task.isCancelled else { return }
        self.error = error.localizedDescription
      }
    }
  }
}

extension MacMetadata {
  var localOnly: String {
    var names = [String]()
    if contains(.tags) { names.append(L("etiquetas do Finder")) }
    if contains(.resourceFork) { names.append(L("bifurcação de recursos")) }
    if contains(.attributes) { names.append(L("atributos estendidos")) }
    return names.joined(separator: ", ")
  }

  var uploadWarning: String {
    isEmpty
      ? ""
      : L("O envio inclui apenas o conteúdo principal. Estes dados ficam no Mac") + " · "
        + localOnly
  }
}
