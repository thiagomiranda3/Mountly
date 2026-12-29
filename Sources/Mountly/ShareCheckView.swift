import MountCore
import SwiftUI

/// Keep one check per native mount. Dismissing the menu must not cancel
/// an explicit read, lose its result or persist filenames to disk.
@MainActor final class ShareCheck: ObservableObject {
  typealias Sample = (bytes: Int64, checksum: String)

  struct Report {
    let local: Sample
    let remote: Sample
    let finished = Date()
    var identical: Bool { local == remote }
  }

  @Published var remote: URL?
  @Published var local: URL?
  @Published var result: Report?
  @Published var error: String?
  @Published var job: Task<Void, Never>?
  @Published var phase: ShareVerification.Phase?
  private var token = UUID()
  @Published var cancelling = false
  @Published private(set) var choosing = false

  func cancel() {
    guard let job else { return }
    cancelling = true
    job.cancel()
  }

  func pick(_ server: Bool, model: Manager, id: UUID) {
    guard let origin = try? MountedOrigin(model, id: id), model.shareChecks[id] === self,
      job == nil
    else { return }
    if choosing {
      model.filePanels[id]?.focusPanel()
      return
    }
    let panel = NSOpenPanel()
    panel.message =
      server
      ? L("Selecione o arquivo deste volume.") : L("Selecione a cópia salva em um disco local.")
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.resolvesAliases = false
    panel.directoryURL = server ? origin.root : FileManager.default.homeDirectoryForCurrentUser
    choosing = true
    Task { [self] in
      defer { choosing = false }
      do {
        guard let file = try await model.chooseURL(panel, on: origin),
          model.shareChecks[id] === self, job == nil
        else { return }
        error = nil
        result = nil
        if server {
          remote = nil
          _ = try ShareVerification.relative(file, under: origin.root)
          remote = file
        } else {
          local = file
        }
      } catch is CancellationError {
      } catch { self.error = error.localizedDescription }
    }
  }

  func compare(model: Manager, summary: Summary) {
    let id = summary.id
    guard let remote, let local, let origin = try? MountedOrigin(model, id: id),
      model.shareChecks[id] === self, !choosing, job == nil, model.working[id] == nil
    else { return }
    result = nil
    error = nil
    let key = UUID()
    token = key
    phase = .local(0)
    job = Task { [self] in
      defer {
        phase = nil
        job = nil
        cancelling = false
        token = UUID()
        model.working[id] = nil
      }
      do {
        let profile = try await model.accountForRead(summary).profile
        try origin.requireMounted(model)
        let checked = try await ShareVerification.compare(
          profile: profile, on: origin.root, file: remote, with: local
        ) { step in
          Task { @MainActor in
            if self.token == key { self.phase = step }
          }
        }
        try origin.requireMounted(model)
        guard model.shareChecks[id] === self else { return }
        result = Report(
          local: (checked.local.bytes, checked.local.checksum),
          remote: (checked.remote.bytes, checked.remote.checksum))
      } catch is CancellationError {
      } catch { self.error = error.localizedDescription }
    }
    model.working[id] = L("Conferindo conteúdo…")
  }
}

struct ShareCheckView: View {
  @ObservedObject var model: Manager
  let summary: Summary
  @ObservedObject var check: ShareCheck
  private var id: UUID { summary.id }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(L("Conferir uma cópia"), systemImage: "checkmark.shield").font(.headline)
      Text(
        L(
          "Compare o conteúdo com uma nova leitura do servidor. O Mountly abre o volume em separado, somente para leitura, e o ejeta ao terminar."
        )
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      choice(L("No volume"), file: check.remote, server: true)
      choice(L("No Mac"), file: check.local, server: false)
      if let result = check.result {
        HStack {
          Label(
            result.identical ? L("Conteúdo idêntico") : L("Conteúdo diferente"),
            systemImage: result.identical
              ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
          )
          .foregroundStyle(result.identical ? Color.green : Color.orange)
          Spacer()
          Text(result.finished, style: .time).font(.caption).foregroundStyle(.secondary)
            .help(result.finished.formatted())
        }
        sample(L("No volume"), result.remote)
        sample(L("No Mac"), result.local)
        Text(L("Conferência por SHA-256. Datas e atributos do Finder ficam fora da comparação."))
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      } else if let error = check.error {
        Text(error).font(.caption).foregroundStyle(.orange).fixedSize(
          horizontal: false, vertical: true)
      }
      if check.job != nil {
        HStack {
          if check.cancelling { Text(L("Cancelando…")) } else { activity }
          Spacer()
          Button(L("Cancelar")) {
            check.cancel()
          }.disabled(check.cancelling)
        }
      } else {
        Button(check.result == nil ? L("Conferir conteúdo") : L("Conferir novamente")) {
          check.compare(model: model, summary: summary)
        }
        .disabled(
          check.choosing || check.remote == nil || check.local == nil || model.working[id] != nil)
      }
    }
  }

  @ViewBuilder private var activity: some View {
    switch check.phase {
    case .local(let f): ProgressView(L("Lendo arquivo local…"), value: f)
    case .remote(let f): ProgressView(L("Lendo o servidor…"), value: f)
    case .mounting: Text(L("Abrindo volume para conferência…"))
    case .ejecting: Text(L("Ejetando volume de conferência…"))
    case nil: EmptyView()
    }
  }

  private func choice(_ label: String, file: URL?, server: Bool) -> some View {
    HStack {
      Text(label).font(.caption).frame(width: 68, alignment: .leading)
      Button {
        check.pick(server, model: model, id: id)
      } label: {
        HStack {
          Image(systemName: server ? "network" : "internaldrive")
          Text(file?.lastPathComponent ?? L("Escolher arquivo…")).lineLimit(1).truncationMode(
            .middle)
          Spacer()
        }.frame(maxWidth: .infinity)
      }
      .help(file?.path ?? label)
      .disabled(check.job != nil)
    }
  }

  private func sample(_ label: String, _ data: ShareCheck.Sample) -> some View {
    HStack {
      Text(label).frame(width: 68, alignment: .leading)
      Text(ByteCountFormatter.string(fromByteCount: data.bytes, countStyle: .file)).help(
        "\(data.bytes.formatted()) bytes")
      Spacer()
      Text(data.checksum.prefix(12) + "…").monospaced().help(data.checksum)
      icon("doc.on.doc", L("Copiar SHA-256") + " · " + label) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(data.checksum, forType: .string)
      }
    }.font(.caption)
  }
}
