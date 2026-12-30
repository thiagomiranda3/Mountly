import MountCore
import SwiftUI

extension Manager {
  private func requireEjected(_ summary: Summary) throws {
    let id = summary.id
    guard profiles.contains(summary), profileIssue == nil, mounts[id] == nil, bridges[id] == nil,
      unconfirmed[id] == nil
    else { throw Failure(L("Volume ocupado.")) }
  }

  func readStoredOriginals(_ summary: Summary) async throws -> StoredOriginals {
    try requireEjected(summary)
    let profile = try await accountForUnmountedProfile(summary).profile
    let catalog = try await StoredOriginals.read(profile)
    try await requireCurrentProfile(profile)
    try requireEjected(summary)
    return catalog
  }

  @discardableResult
  func saveStoredOriginal(
    _ item: StoredOriginals.Item, from catalog: StoredOriginals,
    profile summary: Summary, choosing panel: any MountFilePanel,
    saved: @escaping @MainActor (URL) -> Void = { _ in }
  ) -> Task<Void, Never>? {
    saveStored(catalog, profile: summary, choosing: panel) { destination, parent in
      try await catalog.export(item, to: destination, in: parent)
      saved(destination)
    }
  }

  @discardableResult
  func saveStoredFolder(
    _ selection: StoredOriginals.Selection, from catalog: StoredOriginals,
    profile summary: Summary, choosing panel: any MountFilePanel,
    saved: @escaping @MainActor (URL) -> Void = { _ in }
  ) -> Task<Void, Never>? {
    guard selection.count > 0 else { return nil }
    return saveStored(catalog, profile: summary, choosing: panel) { [self] destination, parent in
      guard let job = reserveCopy(for: summary.id, display: L("Originais no Mac"), indicators: [])
      else { throw Failure(L("Volume ocupado.")) }
      let receipt = summary.kind == .crypt ? summary.name : destination.lastPathComponent
      await executeCopy(job, receipt: receipt) { control, progress in
        try await catalog.exportFolder(
          selection, to: destination, in: parent, control: control, progress: progress)
        saved(destination)
      }
    }
  }

  private func saveStored(
    _ catalog: StoredOriginals, profile summary: Summary, choosing panel: any MountFilePanel,
    operation: @escaping @MainActor (URL, LocalCopyFolder) async throws -> Void
  ) -> Task<Void, Never>? {
    guard summary.id == catalog.profile, canReviewPending(summary.id) else { return nil }
    return savePending(panel, id: summary.id) { [self] destination, parent in
      try requireEjected(summary)
      let current = try await accountForRead(summary).profile
      try requireEjected(summary)
      guard catalog.matches(current) else { throw ProfileList.mismatch }
      try Task.checkCancellation()
      try await operation(destination, parent)
    }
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
  @State private var error: String?
  @State private var saved: URL?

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
    offer = nil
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

  private func choose(_ item: StoredOriginals.Item, in listing: StoredOriginals) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = item.path.remoteName ?? L("Recuperado")
    saved = nil
    model.saveStoredOriginal(item, from: listing, profile: summary, choosing: panel) {
      saved = $0
    }
  }

  private func chooseFolder(_ selection: StoredOriginals.Selection, in listing: StoredOriginals) {
    saved = nil
    model.saveStoredFolder(
      selection, from: listing, profile: summary, choosing: originalFolderPanel()
    ) { destination in
      offer = nil
      saved = destination
    }
  }

  private func size(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }

  @ViewBuilder private func entries(_ listing: StoredOriginals) -> some View {
    HStack {
      Text(L("Neste Mac") + " · " + String(listing.count)).font(.headline)
      Spacer()
      Text(size(listing.bytes)).monospacedDigit()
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
              Text(size(item.size)).font(.caption).foregroundStyle(.secondary)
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
          Button {
            saved = nil
            offer = page.selection
          } label: {
            Label(
              L("Salvar lista em pasta…") + " · " + page.matches.formatted(),
              systemImage: "folder.badge.plus")
          }
          .disabled(!model.canReviewPending(id))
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
          if offer != nil { offer = nil } else { back() }
        }.disabled(busy)
        Text(summary.name).font(.headline).lineLimit(1)
        Spacer()
        if offer == nil { icon("arrow.clockwise", L("Atualizar"), reload).disabled(busy) }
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
        if let offer {
          StoredOriginalFolderOffer(catalog: catalog, selection: offer) {
            chooseFolder(offer, in: catalog)
          }.disabled(!model.canReviewPending(id))
        } else {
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
    .onDisappear {
      offer = nil
      page = nil
      catalog = nil
      request = Request()
    }
  }
}
