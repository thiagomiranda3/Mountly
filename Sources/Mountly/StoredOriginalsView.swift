import MountCore
import SwiftUI

extension StoredOriginals {
  static func formattedSize(_ value: Int64) -> String {
    value == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }
}

/// A request only lives while this view is open. The file picker and any
/// subsequent export are owned by Manager, like other local recovery jobs.
struct StoredOriginalsView: View {
  @ObservedObject var model: Manager
  let summary: Summary
  let back: () -> Void
  private var id: UUID { summary.id }
  private var busy: Bool { model.recoveryJobs[id] != nil }
  private let limit = 6
  private struct Request: Equatable {
    var filter = ""
    var index = 0
  }
  @State private var revision = 0
  @State private var catalog: StoredOriginals?
  @State private var request = Request()
  @State private var page: StoredOriginals.Page?
  @State private var offer: StoredOriginals.Selection?
  @State private var table: StoredOriginals.Item?
  @State private var rebuilt = false
  @State private var checking: UUID?
  @State private var report: StoredOriginals.Audit?
  @State private var sample: EditSession.OfflineAudit?
  @State private var error: String?
  @State private var saved: URL?
  @State private var fileProgress: StoredOriginals.FileProgress?

  init(
    model: Manager, summary: Summary, initial: (StoredOriginals, StoredOriginals.Page)? = nil,
    back: @escaping () -> Void
  ) {
    self.model = model
    self.summary = summary
    self.back = back
    if let initial {
      _catalog = State(initialValue: initial.0)
      _page = State(initialValue: initial.1)
    }
  }

  private func load() async {
    let current = revision
    do {
      let listing = try await model.readStoredOriginals(summary)
      guard current == revision, !Task.isCancelled else { return }
      catalog = listing
    } catch {
      guard current == revision, !Task.isCancelled else { return }
      self.error = error.localizedDescription
    }
  }

  private func reload() {
    checking = nil
    report = nil
    sample = nil
    offer = nil
    table = nil
    rebuilt = false
    page = nil
    catalog = nil
    error = nil
    saved = nil
    request = Request()
    revision &+= 1
  }

  private func search(_ current: Request, in listing: StoredOriginals) async {
    do {
      if !current.filter.isEmpty && current.index == 0 {
        try await Task.sleep(for: .milliseconds(180))
      }
      let result = try await listing.page(
        matching: current.filter, offset: current.index * limit, limit: limit)
      guard !Task.isCancelled, current == request else { return }
      page = result
    } catch {
      guard !Task.isCancelled, current == request else { return }
      self.error = error.localizedDescription
    }
  }

  private func check(_ token: UUID) async {
    guard checking == token, let catalog, let page else { return }
    defer {
      if checking == token { checking = nil }
    }
    let updates = LatestUpdate<EditSession.OfflineAudit>(spacingMS: 150) { value in
      if checking == token { sample = value }
    }
    defer { updates.finish() }
    do {
      let result = try await model.auditStoredOriginals(
        page.selection, from: catalog, profile: summary, progress: updates.submit)
      guard checking == token, !Task.isCancelled else { return }
      report = result
    } catch {
      guard checking == token, !Task.isCancelled else { return }
      self.error = error.localizedDescription
    }
  }

  private func choose(
    _ item: StoredOriginals.Item, in listing: StoredOriginals, recoverWhole: Bool = false
  ) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = item.path.remoteName ?? L("Recuperado")
    if recoverWhole {
      panel.message = L(
        "Escolha um nome novo. A cópia só será salva se corresponder à soma original do arquivo inteiro. Os dados do disco não serão reparados."
      )
    }
    saved = nil
    fileProgress = nil
    model.saveStoredOriginal(
      item, from: listing, profile: summary, choosing: panel, recoverWhole: recoverWhole,
      progress: { fileProgress = $0 }, saved: { saved = $0 })
  }

  private func recreate(_ item: StoredOriginals.Item, in listing: StoredOriginals) {
    fileProgress = nil
    model.recreateStoredTable(
      item, from: listing, profile: summary, progress: { fileProgress = .checkingOriginal($0) },
      finished: {
        table = nil
        report = nil
        rebuilt = true
      })
  }

  private func chooseFolder(_ selection: StoredOriginals.Selection, in listing: StoredOriginals) {
    saved = nil
    model.saveStoredFolder(
      selection, from: listing, profile: summary, choosing: originalFolderPanel()
    ) { destination in
      offer = nil
      report = nil
      saved = destination
    }
  }

  @ViewBuilder private func entries(_ listing: StoredOriginals) -> some View {
    HStack {
      Text(L("Neste Mac") + " · " + String(listing.count)).font(.headline)
      Spacer()
      Text(StoredOriginals.formattedSize(listing.bytes)).monospacedDigit()
    }
    if listing.missing > 0 || listing.incomplete > 0 {
      Text(
        L("Sem cópia local") + " · " + String(listing.missing)
          + "   " + L("Incompletos") + " · " + String(listing.incomplete)
      )
      .font(.caption).foregroundStyle(.secondary)
    }
    if listing.count == 0 {
      Text(L("Nenhum original disponível neste Mac.")).foregroundStyle(.secondary)
    } else {
      TextField(
        L("Filtrar por caminho"),
        text: Binding(
          get: { request.filter },
          set: { value in
            guard value != request.filter else { return }
            page = nil
            request = Request(filter: value)
          })
      ).textFieldStyle(.roundedBorder)
        .task(id: request.filter) { [request] in
          if page == nil { await search(request, in: listing) }
        }
      if let page {
        if page.items.isEmpty {
          Text(L("Nenhum arquivo neste filtro.")).foregroundStyle(.secondary)
        }
        ForEach(page.items) { item in
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
              Text(StoredOriginals.formattedSize(item.size)).font(.caption).foregroundStyle(
                .secondary)
            }
            Spacer(minLength: 2)
            Button(L("Salvar cópia…")) { choose(item, in: listing) }
              .controlSize(.small).disabled(!model.canReviewPending(id))
          }
        }
        if page.matches > limit {
          RecoveryPageControls(
            index: request.index, total: page.matches, limit: limit, count: page.items.count
          ) { index in
            do {
              self.page = try listing.page(of: page.selection, offset: index * limit, limit: limit)
              request.index = index
            } catch {
              self.error = error.localizedDescription
            }
          }
        }
        if page.matches > 0 {
          VStack(alignment: .leading, spacing: 8) {
            Button {
              saved = nil
              offer = page.selection
            } label: {
              Label(
                L("Salvar lista em pasta…") + " · " + page.matches.formatted(),
                systemImage: "folder.badge.plus")
            }
            Button {
              saved = nil
              sample = nil
              rebuilt = false
              checking = UUID()
            } label: {
              Label(
                L("Conferir lista") + " · " + StoredOriginals.formattedSize(page.selection.bytes),
                systemImage: "checkmark.circle")
            }
          }.disabled(!model.canReviewPending(id))
        }
      } else {
        ProgressView().controlSize(.small)
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 11) {
      HStack {
        icon("chevron.backward", L("Voltar")) {
          if table != nil {
            table = nil
          } else if offer != nil {
            offer = nil
          } else if report != nil {
            report = nil
          } else if checking != nil {
            checking = nil
          } else {
            back()
          }
        }.disabled(busy)
        Text(summary.name).font(.headline).lineLimit(1)
        Spacer()
        if table == nil && offer == nil && checking == nil {
          icon("arrow.clockwise", L("Atualizar"), reload).disabled(busy)
        }
      }
      Text(L("Originais do disco")).font(.title3.bold())
      Text(
        L(
          "Recupere o conteúdo da primeira montagem. Cada cópia é conferida sem acessar o servidor. As edições posteriores ficam de fora."
        )
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let error {
        Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      } else if let catalog {
        if let table {
          StoredTableOffer(
            item: table, confirm: { recreate(table, in: catalog) },
            cancel: { self.table = nil }
          ).disabled(!model.canReviewPending(id))
        } else if let offer {
          StoredOriginalFolderOffer(
            catalog: catalog, selection: offer, skipped: report?.unconfirmed.count
          ) {
            chooseFolder(offer, in: catalog)
          }.disabled(!model.canReviewPending(id))
        } else if let report {
          StoredOriginalAuditView(
            catalog: catalog, report: report,
            recover: { item in
              choose(item, in: catalog, recoverWhole: true)
            },
            repair: { item in
              saved = nil
              table = item
            }
          ) {
            offer = report.verified
          }.disabled(!model.canReviewPending(id))
        } else if checking != nil, let page {
          StoredOriginalAuditProgress(selection: page.selection, sample: sample) { checking = nil }
        } else {
          if rebuilt {
            Label(L("Tabela recriada. Confira a lista novamente."), systemImage: "checkmark.circle")
              .foregroundStyle(.teal).font(.callout)
          }
          entries(catalog).disabled(busy)
        }
      } else {
        HStack {
          ProgressView().controlSize(.small)
          Text(L("Lendo o índice local…"))
        }
      }
      if busy, let job = model.copies[id] {
        CopyProgress(model: model, job: job)
      } else if busy, let fileProgress {
        StoredFileMeter(progress: fileProgress) { CancelRecovery(model: model, id: id) }
      } else if busy {
        HStack {
          ProgressView().controlSize(.small)
          Text(model.working[id] ?? L("Escolha o destino…")).lineLimit(1)
          Spacer()
          CancelRecovery(model: model, id: id)
        }
      } else if let saved {
        HStack {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          Text(saved.lastPathComponent).lineLimit(1).truncationMode(.middle)
          Spacer()
          icon("folder", L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([saved])
          }
        }
      }
    }
    .task(id: revision) { if catalog == nil { await load() } }
    .task(id: checking) { [checking] in
      if let checking { await check(checking) }
    }
    .onChange(of: busy) { _, active in
      if !active { fileProgress = nil }
    }
    .onDisappear {
      fileProgress = nil
      checking = nil
      report = nil
      sample = nil
      offer = nil
      table = nil
      rebuilt = false
      page = nil
      catalog = nil
      request = Request()
    }
  }
}
