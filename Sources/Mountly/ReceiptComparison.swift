import MountCore
import Observation
import SwiftUI

/// Compare the bytes chosen now. The UI has neither an Account nor a
/// reference that can be used to perform a remote operation.
@MainActor @Observable final class ReceiptComparison {
  enum Outcome: Equatable {
    case reading(Double)
    case finished(Bool)
    case failed(String)
  }

  struct Report {
    let item: BatchReceipts.Summary
    let filename: String
    var outcome: Outcome
  }

  private(set) var report: Report?
  private(set) var work: Task<Void, Never>?
  private var panel: NSOpenPanel?
  private var generation = 0

  #if DEBUG
    /// A short-lived hosting view will clear its own model on disappearance.
    /// Do not let snapshot teardown cancel a later operation in the probe.
    func snapshot() -> ReceiptComparison {
      let viewState = ReceiptComparison()
      viewState.report = report
      return viewState
    }
  #endif

  func clear() {
    generation &+= 1
    work?.cancel()
    work = nil
    panel?.cancel(nil)
    panel = nil
    report = nil
  }

  func start(
    _ item: BatchReceipts.Summary, in group: BatchReceipts.ArchiveFolder,
    mounts: @escaping @MainActor () -> [URL],
    selected: URL? = nil, base: URL = CloudCopyRecord.root
  ) {
    guard work == nil, item.recognized else { return }
    generation &+= 1
    let revision = generation
    report = nil
    work = Task { [self] in
      defer {
        if generation == revision { work = nil }
      }
      guard !Task.isCancelled, generation == revision else { return }
      let url: URL
      if let selected {
        url = selected
      } else {
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.message = L("Escolha um arquivo deste Mac para comparar com a tentativa de envio.")
        picker.prompt = L("Comparar")
        panel = picker
        let response = await picker.begin()
        guard generation == revision else { return }
        panel = nil
        guard response == .OK, let file = picker.url else { return }
        url = file
      }
      report = Report(item: item, filename: url.lastPathComponent, outcome: .reading(0))
      do {
        let match = try await CloudCopyRecord.compareLocal(
          item, in: group, file: url, excluding: mounts(), base: base
        ) { [weak self] fraction in
          Task { @MainActor [weak self] in
            guard let self, self.generation == revision,
              case .reading(let current) = self.report?.outcome, fraction > current
            else { return }
            self.report?.outcome = .reading(fraction)
          }
        }
        try Task.checkCancellation()
        if generation == revision { report?.outcome = .finished(match) }
      } catch is CancellationError {
        if generation == revision { report = nil }
      } catch {
        if generation == revision { report?.outcome = .failed(error.localizedDescription) }
      }
    }
  }
}

struct ReceiptComparisonView: View {
  let report: ReceiptComparison.Report
  let clear: () -> Void
  let another: () -> Void

  var body: some View {
    VStack(spacing: 10) {
      Text(verbatim: report.filename)
        .lineLimit(1).truncationMode(.middle).font(.headline).help(report.filename)
      Text(
        verbatim: report.item.date.formatted(date: .abbreviated, time: .standard)
          + " · " + String(report.item.id.lastPathComponent.prefix(8))
      )
      .monospacedDigit().foregroundStyle(.secondary)
      switch report.outcome {
      case .reading(let progress):
        ProgressView(L("Comparando o conteúdo local…"), value: progress).frame(maxWidth: 315)
        Button(L("Cancelar"), action: clear)
      case .finished(let same):
        Label(
          same
            ? L("O conteúdo coincide com a tentativa.") : L("O conteúdo é diferente da tentativa."),
          systemImage: same ? "doc.on.doc" : "doc.badge.ellipsis"
        )
        .font(.headline)
        Text(
          L(
            "A comparação usa apenas os bytes do arquivo e o registro local. Ela não confirma o envio à nuvem."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
        actions
      case .failed(let message):
        Text(message).foregroundStyle(.orange).textSelection(.enabled).lineLimit(4).help(message)
        actions
      }
    }
    .multilineTextAlignment(.center)
    .padding(14)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
  }

  private var actions: some View {
    HStack {
      Button(L("Voltar aos registros"), action: clear)
      Button(L("Comparar outro arquivo…"), action: another)
    }
  }
}
