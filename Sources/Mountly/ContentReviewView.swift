import MountCore
import SwiftUI

/// A read-only check. Selecting the filter never starts a download.
struct ContentReviewView: View {
  let plan: TransferPreview
  let matching: [Int]?
  var completed: ((ContentReport) -> Void)? = nil
  @Environment(\.dismiss) private var dismiss
  @State var batch: ContentBatch?
  @State var report: ContentReport?
  @State var sample: ContentBatch.Progress?
  @State var outcome = ContentReport.Outcome.different
  @State private var requested = false
  @State private var issue: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(
        report == nil ? L("Conferir conteúdo") : L("Resultado da conferência"),
        systemImage: "doc.text.magnifyingglass"
      ).font(.title3.bold())
      AdditionLocations(source: plan.source.label, destination: plan.destination.label)
      Divider()
      if let issue {
        Text(L("Verificação interrompida. Nenhum resultado parcial foi mantido."))
          .font(.headline)
        Text(issue).foregroundStyle(.orange).lineLimit(5).textSelection(.enabled)
      } else if let report {
        results(report)
      } else if let batch {
        if let sample {
          ReviewReadProgress(sample: sample, count: batch.count, total: batch.bytes)
        } else {
          review(batch)
        }
      } else {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
      }
      HStack {
        if let report {
          Text(report.finished.formatted(date: .abbreviated, time: .standard))
            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        Spacer()
        Button(issue == nil && report == nil ? L("Cancelar") : L("Fechar")) { dismiss() }
          .keyboardShortcut(.cancelAction)
        if batch != nil, report == nil, sample == nil, issue == nil {
          Button(L("Conferir conteúdo")) {
            sample = .starting
            requested = true
          }.buttonStyle(.borderedProminent)
        }
      }
    }
    .padding(20)
    .frame(width: 530)
    .background(Color(nsColor: .windowBackgroundColor))
    .task {
      guard batch == nil, report == nil else { return }
      do {
        let selected = try await plan.selectContents(matching)
        try Task.checkCancellation()
        batch = selected
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
    .task(id: requested) {
      guard requested, let batch, report == nil, issue == nil else { return }
      let updates = LatestUpdate<ContentBatch.Progress>(spacingMS: 160) { sample = $0 }
      defer { updates.finish() }
      do {
        let result = try await batch.check(progress: updates.submit)
        try Task.checkCancellation()
        outcome = result.firstOutcome
        report = result
        completed?(result)
      } catch {
        if !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }

  @ViewBuilder private func review(_ batch: ContentBatch) -> some View {
    HStack(spacing: 18) {
      metric(L("Arquivos"), batch.count.formatted())
      metric(L("Leitura estimada"), readSize(batch.bytes))
      metric(L("Via Mountly"), readSize(batch.remoteBytes))
    }
    ReviewPathPage(count: batch.count, paths: batch.paths)
    Text(
      L(
        "A conferência lê os dois lados sem alterar arquivos. O total inclui releituras. Pastas do Finder também podem usar a rede."
      )
    )
    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    if batch.remoteBytes > 0 {
      Text(L("O provedor pode cobrar pelas consultas e pelo tráfego."))
        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func metric(_ label: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.callout).foregroundStyle(.secondary)
      Text(value).font(.headline.monospacedDigit())
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private func results(_ report: ContentReport) -> some View {
    Picker(L("Resultado"), selection: $outcome) {
      forOutcome(.different, L("Diferentes"), report)
      forOutcome(.uncertain, L("Sem confirmação"), report)
      forOutcome(.identical, L("Idênticos"), report)
    }.pickerStyle(.segmented).labelsHidden()
    ReviewPathPage(count: report.count(outcome)) { report.paths(outcome, $0) }
      .id(outcome)
    Text(
      outcome == .uncertain && report.count(.uncertain) > 0
        ? L("Os dados mudaram entre leituras. Atualize a simulação antes de conferir de novo.")
        : L("Resultado desta leitura. Nenhum arquivo foi alterado.")
    )
    .font(.callout).foregroundStyle(.secondary)
    .fixedSize(horizontal: false, vertical: true).frame(minHeight: 35, alignment: .topLeading)
  }

  private func forOutcome(_ key: ContentReport.Outcome, _ name: String, _ report: ContentReport)
    -> some View
  {
    Text(name + " · " + report.count(key).formatted()).tag(key)
  }
}

/// Retain only a page of path labels. Use a distinct identity per category.
struct ReviewPathPage: View {
  let count: Int
  let paths: (Range<Int>) -> [String]
  @State private var offset = 0
  private let pageSize = 100

  var body: some View {
    let start = min(offset, count)
    let end = min(start + pageSize, count)
    VStack(spacing: 8) {
      Group {
        if count == 0 {
          Text(L("Nenhum arquivo nesta categoria.")).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
              ForEach(paths(start..<end), id: \.self) { path in
                Text(path).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
              }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
          }.id(start)
        }
      }.frame(height: 165)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
      HStack {
        if count > 0 {
          Text("\(start + 1)–\(end) / \(count)").monospacedDigit().foregroundStyle(.secondary)
        }
        Spacer()
        Button(L("Anterior")) { offset = max(0, start - pageSize) }.disabled(start == 0)
        Button(L("Próxima")) { offset = end }.disabled(end == count)
      }.controlSize(.small).opacity(count > pageSize ? 1 : 0).accessibilityHidden(count <= pageSize)
    }.font(.callout)
  }
}

func readSize(_ bytes: Int64) -> String {
  bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct ReviewReadProgress: View {
  let sample: ContentBatch.Progress
  let count: Int
  let total: Int64?

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      switch sample {
      case .starting, .validating:
        HStack {
          ProgressView().controlSize(.small)
          Text(sample == .starting ? L("Listando pastas…") : L("Revalidando as pastas…"))
        }
      case .reading(let number, let path, let bytes):
        HStack {
          Text("\(number) / \(count)")
          Spacer()
          Text(
            total.map { readSize(bytes) + " / " + readSize($0) }
              ?? String(format: L("%@ lidos"), readSize(bytes))
          ).foregroundStyle(.secondary)
        }.font(.callout.monospacedDigit())
        let value =
          if let total, total > 0 { Double(bytes) / Double(total) } else {
            Double(number - 1) / Double(count)
          }
        ProgressView(value: value)
          .accessibilityLabel(L("Conferindo conteúdo…"))
        Text(path).lineLimit(1).truncationMode(.middle).help(path)
      }
    }.frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
  }
}
