import MountCore
import SwiftUI

struct CancelRecovery: View {
  @ObservedObject var model: Manager
  let id: UUID

  var body: some View {
    if let job = model.recoveryJobs[id] {
      Button(job.isCancelled ? L("Cancelando…") : L("Cancelar")) { model.cancelRecovery(id) }
        .controlSize(.small).disabled(job.isCancelled)
    }
  }
}

struct RecoveryList: View {
  @ObservedObject var model: Manager
  let session: EditSession
  let id: UUID
  let back: () -> Void
  private typealias Page = EditSession.RecoveryPage

  private struct Request: Equatable {
    let session: ObjectIdentifier
    var query = ""
    var page = 0
    var measure = false
    var revision: UInt64 = 0
  }

  private struct Response {
    let request: Request
    let page: Page?
  }

  @State private var response: Response?
  @State private var index = 0
  @State private var measure = false
  @State private var revision: UInt64 = 0
  private var request: Request {
    Request(
      session: ObjectIdentifier(session), query: query, page: index, measure: measure,
      revision: revision)
  }

  init(
    model: Manager, session: EditSession, id: UUID, back: @escaping () -> Void,
    initial: EditSession.RecoveryPage? = nil
  ) {
    self.model = model
    self.session = session
    self.id = id
    self.back = back
    if let initial {
      _response = State(
        initialValue: Response(
          request: Request(session: ObjectIdentifier(session)), page: initial))
    }
  }

  private struct Removal {
    let origin: CopyOrigin
    let item: EditSession.RecoveryCopy
    let keeping: EditSession.RetainedCopy
  }
  @State private var removal: Removal?
  @State private var inspection: RecoverySheet?
  @State private var originals = false
  @State private var query = ""
  private func filter(_ text: String) {
    index = 0
    query = text
    measure = false
  }

  private func load(_ desired: Request) async {
    guard response?.request != desired else { return }
    let previous = response?.request.revision == desired.revision ? response?.page : nil
    do {
      if !desired.query.isEmpty, response?.request.query != desired.query {
        try await Task.sleep(for: .milliseconds(225))
      }
      let next = try await session.recoveryPage(
        index: desired.page, matching: desired.query, measure: desired.measure, previous: previous)
      try Task.checkCancellation()
      guard desired == request else { return }
      response = Response(request: desired, page: next)
      #if DEBUG
        PendingMeter.historyLoaded = (next.total, next.rows.count)
      #endif
    } catch is CancellationError {
    } catch {
      guard !Task.isCancelled, desired == request else { return }
      response = Response(request: desired, page: nil)
    }
  }

  private func export(_ item: EditSession.RecoveryCopy) {
    guard let origin = try? CopyOrigin(model, id: id), origin.bridge.edits === session else {
      return
    }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = item.path.remoteName ?? "Copy"
    model.runRecovery(id) {
      try await origin.export(panel, in: model, edits: session, phase: L("Salvando cópia…")) {
        dest, folder in
        try await session.exportCopy(item, to: dest, in: folder)
        NSWorkspace.shared.activateFileViewerSelecting([dest])
      }
    }
  }
  private func compare(_ item: EditSession.RecoveryCopy, removing: Bool) {
    guard let origin = try? CopyOrigin(model, id: id), origin.bridge.edits === session else {
      return
    }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = false
    panel.message =
      removing
      ? L(
        "Selecione uma cópia já salva fora dos dados do disco. O Mountly vai conferir os bytes antes de liberar a remoção."
      ) : L("Selecione o arquivo a comparar. A leitura completa pode baixar conteúdo remoto.")
    model.runRecovery(id) {
      guard let other = try await model.chooseURL(panel, on: origin.mount) else { return }
      try origin.requireAvailable(model)
      guard origin.bridge.edits === session else { return }
      let phase = L("Comparando versões…")
      model.working[id] = phase
      defer { if model.unconfirmed[id] == nil { model.working[id] = nil } }
      if removing {
        let folder = try await origin.checkExport(
          model, file: other, edits: session, phase: phase, freeName: false)
        let selected = try await EditSession.RetainedCopy.select(other, in: folder)
        try origin.requireAvailable(model, working: phase)
        removal = Removal(origin: origin, item: item, keeping: selected)
      } else {
        let result = try await session.compareCopy(item, with: other)
        try origin.requireAvailable(model, working: phase)
        inspection = RecoverySheet(source: item.path, chosen: other.path, result: result)
      }
    }
  }

  private func entry(_ item: EditSession.RecoveryCopy) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: item.path).lineLimit(1).truncationMode(.middle).help(Text(verbatim: item.path))
      Text(
        (item.local ? "Mac" : L("Servidor")) + " · "
          + item.time.formatted(date: .numeric, time: .shortened) + " · "
          + ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
      ).font(.caption).foregroundStyle(.secondary)
      HStack {
        Button(L("Salvar cópia…")) { export(item) }.controlSize(.small)
        Button(L("Comparar…")) { compare(item, removing: false) }.controlSize(.small)
        Spacer()
        icon("trash", L("Mover para o Lixo")) { compare(item, removing: true) }
      }
    }
  }

  @ViewBuilder private func history(_ page: Page) -> some View {
    if page.incomplete {
      Label(
        L("Há registros que não puderam ser conferidos."), systemImage: "exclamationmark.triangle"
      )
      .font(.caption).foregroundStyle(.orange)
    }
    if page.rows.isEmpty {
      Text(
        query.isEmpty ? L("Nenhuma cópia de recuperação.") : L("Nenhum registro para este filtro.")
      )
      .foregroundStyle(.secondary)
    } else {
      if page.total > Page.limit {
        RecoveryPageControls(
          index: page.index, total: page.total, limit: Page.limit, count: page.rows.count
        ) { index = $0 }
      }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 8) {
          ForEach(page.rows) { row in
            if let copy = row.copy {
              entry(copy)
            } else {
              HStack {
                Text(verbatim: row.id.lastPathComponent)
                  .font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer()
                icon("folder", L("Mostrar no Finder")) {
                  NSWorkspace.shared.activateFileViewerSelecting([row.id])
                }
              }
            }
            Divider()
          }
        }
      }.frame(height: 240).id(page.index)
    }
  }

  private func choices(_ desired: Request) -> some View {
    let visible = response?.request == desired
    let page = visible ? response?.page : nil
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        icon("chevron.backward", L("Voltar"), back)
        Text(L("Cópias de recuperação")).font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar")) { revision &+= 1 }
        icon("folder", L("Mostrar no Finder")) { NSWorkspace.shared.open(session.recoveryFolder) }
          .disabled(page == nil || (page?.total == 0 && query.isEmpty))
      }
      Button(L("Originais do disco")) { originals = true }
      Text(
        L(
          "Para remover um backup, indique uma cópia independente já salva no Mac. O Mountly confere o conteúdo antes da remoção."
        )
      )
      .font(.callout).fixedSize(horizontal: false, vertical: true)
      HStack {
        TextField(L("Filtrar por nome"), text: Binding(get: { query }, set: filter))
          .textFieldStyle(.roundedBorder)
        if let page {
          if let bytes = page.bytes, page.total > 0 {
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).font(.caption)
          } else if page.total > Page.limit && !measure && query.isEmpty {
            Button(L("Calcular total")) { measure = true }.controlSize(.small)
              .help(L("Ler os registros locais para somar os tamanhos."))
          }
        } else if !visible && (!query.isEmpty || measure) {
          Button(L("Cancelar")) { filter("") }.controlSize(.small)
        }
      }
      if let page {
        history(page)
      } else if visible {
        Label(
          L("Não foi possível ler a pasta de recuperação."), systemImage: "exclamationmark.triangle"
        )
        .font(.caption).foregroundStyle(.orange)
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 240)
      }
    }
  }

  var body: some View {
    let desired = request
    VStack(alignment: .leading, spacing: 10) {
      choices(desired).disabled(
        model.working[id] != nil || model.copies[id] != nil || model.recoveryJobs[id] != nil)
      HStack {
        if let message = model.working[id] { Text(message).font(.caption) }
        CancelRecovery(model: model, id: id)
      }
    }
    .sheet(isPresented: $originals) {
      OriginalRecoveryView(model: model, session: session, id: id)
    }
    .task(id: desired) { await load(desired) }
    .sheet(item: $inspection) { $0 }
    .confirmationDialog(
      L("Mover esta cópia de recuperação para o Lixo?"),
      isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
      titleVisibility: .visible, presenting: removal
    ) { choice in
      Button(L("Mover para o Lixo"), role: .destructive) {
        model.runRecovery(id) {
          try choice.origin.requireAvailable(model)
          guard choice.origin.bridge.edits === session else { return }
          model.working[id] = L("Comparando versões…")
          defer { if model.unconfirmed[id] == nil { model.working[id] = nil } }
          try await session.trashCopy(choice.item, keeping: choice.keeping)
          revision &+= 1
        }
      }
      Button(L("Cancelar"), role: .cancel) {}
    } message: { choice in
      Text(choice.item.path + "\n" + L("Manter") + " · " + choice.keeping.url.path)
    }
  }
}
