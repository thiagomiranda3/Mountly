import MountCore
import SwiftUI

extension Manager {
  private func incomingProfile(_ summary: Summary) async throws -> Profile {
    guard profiles.contains(summary), profileIssue == nil, unconfirmed[summary.id] == nil else {
      throw ProfileList.mismatch
    }
    let profile: Profile
    if let bridge = bridges[summary.id] {
      profile = bridge.storage.profile
    } else {
      profile = try await accountForRead(summary).profile
    }
    try await requireCurrentProfile(profile)
    guard profiles.contains(summary) else { throw ProfileList.mismatch }
    return profile
  }

  func readIncoming(_ summary: Summary) async throws -> OfflineInbox? {
    let profile = try await incomingProfile(summary)
    let result = try await OfflineInbox.read(profile)
    try await requireCurrentProfile(profile)
    return result
  }

  @discardableResult
  func saveIncoming(
    _ batch: OfflineInbox, profile: Summary, choosing panel: any MountFilePanel,
    saved: @escaping @MainActor (URL) -> Void
  ) -> Task<Void, Never>? {
    guard profile.id == batch.profile else { return nil }
    return savePending(panel, id: profile.id) { [self] destination, parent in
      guard batch.matches(try await incomingProfile(profile)) else { throw ProfileList.mismatch }
      guard let job = reserveCopy(for: profile.id, display: L("Versões recebidas"), indicators: [])
      else { throw Failure(L("Volume ocupado.")) }
      await executeCopy(job, receipt: destination.lastPathComponent) { control, progress in
        try await batch.save(to: destination, in: parent, control: control, progress: progress)
        saved(destination)
      }
    }
  }

  func trashIncoming(
    _ batch: OfflineInbox, profile: Summary, finished: @escaping @MainActor () -> Void
  ) {
    let id = profile.id
    guard id == batch.profile, canReviewPending(id) else { return }
    runPendingAction(id, status: L("Conferindo versões recebidas…")) { [self] in
      guard batch.matches(try await incomingProfile(profile)) else { throw ProfileList.mismatch }
      try await batch.trash()
      if listChecks[id]?.hasIncoming == true { clearListCheck(id) }
      finished()
    }
  }
}

/// Opens on request only. No network access, list membership or active
/// mount is needed to export a previously received set.
struct OfflineInboxView: View {
  @ObservedObject var model: Manager
  let summary: Summary
  let back: () -> Void
  @State private var revision = 0
  @State private var loaded = false
  @State private var received: OfflineInbox?
  @State private var problem: String?
  @State private var saved: URL?
  @State private var confirmTrash = false
  @State private var page = 0
  private let pageSize = 5
  private var id: UUID { summary.id }
  private var busy: Bool { !model.canReviewPending(id) }

  init(model: Manager, summary: Summary, initial: OfflineInbox? = nil, back: @escaping () -> Void) {
    self.model = model
    self.summary = summary
    self.back = back
    if let initial {
      _received = State(initialValue: initial)
      _loaded = State(initialValue: true)
    }
  }

  private func load(_ current: Int) async {
    do {
      let result = try await model.readIncoming(summary)
      guard !Task.isCancelled, current == revision else { return }
      received = result
      loaded = true
    } catch {
      if !Task.isCancelled && current == revision { problem = error.localizedDescription }
    }
  }

  private func reload() {
    saved = nil
    received = nil
    problem = nil
    confirmTrash = false
    page = 0
    loaded = false
    revision &+= 1
  }

  private func choose(_ batch: OfflineInbox) {
    saved = nil
    let panel = originalFolderPanel()
    panel.nameFieldStringValue = L("Versões recebidas")
    model.saveIncoming(batch, profile: summary, choosing: panel) { saved = $0 }
  }

  @ViewBuilder private func files(_ batch: OfflineInbox) -> some View {
    let rows = batch.paths.dropFirst(page * pageSize).prefix(pageSize)
    VStack(alignment: .leading, spacing: 3) {
      Text(verbatim: batch.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        .privacySensitive()
      Text(
        batch.received.formatted(date: .numeric, time: .shortened) + " · "
          + ListDownloadNotice.size(batch.count, batch.bytes)
      )
      .font(.caption).foregroundStyle(.secondary)
    }
    Divider()
    ForEach(rows, id: \.self) { path in
      HStack(spacing: 7) {
        Image(systemName: "doc").foregroundStyle(.secondary)
        Text(verbatim: path).lineLimit(2).truncationMode(.middle).help(path)
          .textSelection(.enabled).privacySensitive()
      }
    }
    if batch.count > pageSize {
      RecoveryPageControls(index: page, total: batch.count, limit: pageSize, count: rows.count) {
        page = $0
      }
    }
    Divider()
    HStack {
      Button(L("Salvar lote em pasta…")) { choose(batch) }.buttonStyle(.borderedProminent)
      Spacer()
      Button(L("Mover para o Lixo…")) { confirmTrash = true }
        .alert(L("Mover as versões recebidas para o Lixo?"), isPresented: $confirmTrash) {
          Button(L("Cancelar"), role: .cancel) {}
          Button(L("Mover para o Lixo"), role: .destructive) {
            model.trashIncoming(batch, profile: summary, finished: reload)
          }
        } message: {
          Text(
            L(
              "Guarde primeiro uma cópia do lote inteiro. Os originais, os rascunhos e o servidor permanecem intactos. Uma nova conexão poderá baixar os mesmos arquivos."
            ))
        }
    }.disabled(busy)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 11) {
      HStack {
        icon("chevron.backward", L("Voltar"), back)
        Text(summary.name).font(.headline).lineLimit(1)
        Spacer()
        icon("arrow.clockwise", L("Atualizar"), reload).disabled(busy)
      }
      Text(L("Versões recebidas")).font(.title3.bold())
      Text(
        L(
          "Cópias do servidor guardadas neste Mac. Salvar o lote cria uma pasta nova com todos os arquivos, sem alterar o disco de edição."
        )
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let problem {
        Text(verbatim: problem).foregroundStyle(.orange).fixedSize(
          horizontal: false, vertical: true)
      } else if let received {
        files(received)
      } else if loaded {
        Text(L("Nenhuma versão aguardando revisão.")).foregroundStyle(.secondary)
      } else {
        ProgressView().controlSize(.small)
      }
      if model.recoveryJobs[id] != nil {
        HStack {
          ProgressView().controlSize(.small)
          Text(model.working[id] ?? L("Escolha o destino…")).lineLimit(1)
          Spacer()
          CancelRecovery(model: model, id: id)
        }
      } else if let phase = model.working[id] {
        Text(verbatim: phase).foregroundStyle(.secondary)
      } else if let saved {
        HStack {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          Text(verbatim: saved.lastPathComponent).lineLimit(1).truncationMode(.middle)
          Spacer()
          icon("folder", L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([saved])
          }
        }
      }
    }
    .padding(16)
    .task(id: revision) { [revision] in if !loaded { await load(revision) } }
  }
}
