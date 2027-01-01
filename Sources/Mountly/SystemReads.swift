import MountCore
import SwiftUI

extension ReadActivity.Interruption {
  var title: String {
    if cause == .earlier { return L("Outras leituras interrompidas") }
    return attributes ? L("Leitura de atributos interrompida") : L("Leitura interrompida")
  }

  static func summary(_ issues: [Self]) -> String {
    guard let latest = issues.first else { return "" }
    let title: String
    if issues.count == 1 {
      title = latest.title
    } else {
      let number = issues.last?.cause == .earlier ? "\(issues.count - 1)+" : "\(issues.count)"
      title = L("Avisos de leitura") + " (" + number + ")"
    }
    return [title, latest.filename].compactMap { $0 }.joined(separator: " · ")
  }
}

/// The system may be previewing, copying or indexing. A file size is not
/// a progress target for these reads and the destination is unknown.
struct SystemReads: View {
  let name: String
  let meter: ReadActivity
  var readOnlyDisk = false
  var supportsVerifiedCopy = true
  @State private var sample: ReadActivity.Snapshot?
  @State private var preparations = [ReadActivity.Preparation]()
  @State private var showingPreparation = false

  private func summary(_ item: ReadActivity.Item) -> String {
    var text = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
    if let rate = item.bytesPerSecond {
      text +=
        " · "
        + ByteCountFormatter.string(
          fromByteCount: Int64(min(rate, 1e18)), countStyle: .file) + "/s"
    }
    return text
  }
  func card(_ sample: ReadActivity.Snapshot) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Label(name, systemImage: "externaldrive").lineLimit(1)
        Spacer()
        Text(summary(sample.total)).monospacedDigit().fixedSize()
      }.font(.subheadline.bold())
      Text(L("Leituras recentes do macOS")).font(.caption.weight(.medium))
      ForEach(sample.items.prefix(3)) { item in
        HStack {
          Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
          Spacer()
          Text(summary(item)).monospacedDigit().fixedSize()
        }.font(.caption)
      }
      Text(
        supportsVerifiedCopy
          ? L(
            "Inclui prévias. O Finder não informa o destino do arraste ou da colagem. Para conferir os bytes, use Salvar cópia offline…"
          )
          : L("Inclui prévias. Confira o destino no Finder antes de apagar o original.")
      )
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(9).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    .padding(.bottom, 6)
  }

  private func status(_ work: ReadActivity.Preparation) -> (String, Double) {
    switch work.phase {
    case .loading(0):
      return (L("Aguardando dados do servidor…"), 0)
    case .loading(let done):
      let fraction = Double(done) / Double(max(1, work.length))
      return (L("Recebendo dados") + " · " + String(Int(100 * fraction)) + "%", fraction)
    case .verifying(let fraction):
      return (L("Conferindo dados") + " · " + String(Int(100 * fraction)) + "%", fraction)
    }
  }

  func preparing(_ work: [ReadActivity.Preparation]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(name, systemImage: "externaldrive").lineLimit(1).font(.subheadline.bold())
      Text(L("Preparando leitura para o macOS")).font(.caption.weight(.medium))
      ForEach(work.prefix(3)) { job in
        let (title, fraction) = status(job)
        VStack(alignment: .leading, spacing: 3) {
          HStack {
            Text(job.path ?? L("Arquivo")).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: job.length, countStyle: .file))
              .monospacedDigit().fixedSize()
          }
          ProgressView(value: fraction).accessibilityLabel(title)
          Text(title).monospacedDigit()
        }.font(.caption)
      }
      Text(L("O macOS recebe o trecho solicitado depois da conferência."))
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(9).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    .padding(.bottom, 6)
  }

  private func guidance(_ issue: ReadActivity.Interruption) -> String {
    switch issue.cause {
    case .earlier:
      L("Há avisos anteriores fora desta lista. Confira também as cópias anteriores deste disco.")
    case .changed where issue.attributes:
      L("Confira a versão dos atributos na origem e faça uma nova cópia com outro nome.")
    case .missing where issue.attributes:
      L("Os atributos não foram encontrados na origem. Confira se há uma versão anterior.")
    case .changed:
      readOnlyDisk
        ? L(
          "A versão mudou. Ejete e monte o disco para conferir o arquivo antes de copiar de novo.")
        : L(
          "A versão mudou. Confira o arquivo na origem e preserve as edições locais antes de tentar de novo."
        )
    case .access: L("Acesso recusado. Confira a conta e a permissão de leitura.")
    case .missing: L("O arquivo não foi encontrado. Confira o nome e a pasta na origem.")
    case .unavailable: L("A leitura foi interrompida. Confira a conexão e tente novamente.")
    case .space:
      L("Espaço insuficiente para a leitura. Confira o espaço livre no Mac e na origem.")
    case .unverified:
      L(
        "Não foi possível confirmar os dados. Confira a origem e faça uma nova cópia com outro nome."
      )
    }
  }

  @ViewBuilder func interrupted(_ issues: [ReadActivity.Interruption]) -> some View {
    ForEach(issues.prefix(2)) { issue in interrupted(issue) }
    if issues.count > 2 {
      DisclosureGroup {
        ForEach(issues.dropFirst(2)) { issue in interrupted(issue) }
      } label: {
        Text(L("Mais avisos de leitura") + " (\(issues.count - 2))").font(.caption.bold())
      }
      .padding(.bottom, 6)
    }
  }

  func interrupted(_ issue: ReadActivity.Interruption) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Label(issue.title, systemImage: "exclamationmark.triangle")
          .font(.subheadline.bold()).foregroundStyle(.orange)
        Spacer()
        Text(issue.date, style: .time).font(.caption).foregroundStyle(.secondary)
        Button {
          meter.dismiss(issue.id)
        } label: {
          Image(systemName: "xmark.circle")
        }
        .buttonStyle(.borderless).help(L("Dispensar aviso de leitura"))
        .accessibilityLabel(
          [L("Dispensar aviso de leitura"), name, issue.filename].compactMap { $0 }.joined(
            separator: " · "))
      }
      Text([name, issue.filename].compactMap { $0 }.joined(separator: " · "))
        .lineLimit(1).truncationMode(.middle).font(.caption.bold())
      if issue.attributes {
        Text(L("A cópia pode estar sem etiquetas ou outros atributos. Preserve o original."))
          .font(.caption).fixedSize(horizontal: false, vertical: true)
      }
      Text(guidance(issue)).font(.caption).fixedSize(horizontal: false, vertical: true)
    }
    .padding(9).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    .padding(.bottom, 6)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showingPreparation && !preparations.isEmpty {
        preparing(preparations)
          .task(id: preparations) {
            // Pick up the last coalesced block even if the server has
            // stalled. A stable snapshot does not schedule another task.
            do { try await Task.sleep(for: .milliseconds(270)) } catch { return }
            guard !Task.isCancelled else { return }
            let latest = meter.preparations
            if preparations != latest { preparations = latest }
          }
      }
      if let sample {
        card(sample)
          .task(id: sample.total.last) {
            // Finish the last throttled update, then clear the rate and the
            // card at their deadlines. New reads supersede these deadlines.
            for delay in [Duration.milliseconds(270), .seconds(2), .seconds(6)] {
              do {
                try await Task.sleep(until: sample.total.last + delay, clock: .continuous)
              } catch { return }
              guard !Task.isCancelled else { return }
              self.sample = meter.snapshot()
            }
          }
      }
    }
    .task(id: preparations.isEmpty) {
      // Skip flashes while browsing small previews. One delay only while
      // this view is open, no periodic refresh during a stalled read.
      showingPreparation = false
      guard !preparations.isEmpty else { return }
      do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
      guard !Task.isCancelled, !preparations.isEmpty else { return }
      preparations = meter.preparations
      showingPreparation = !preparations.isEmpty
    }
    .task(id: ObjectIdentifier(meter)) {
      sample = nil
      preparations = []
      for await _ in meter.events() {
        if Task.isCancelled { return }
        sample = meter.snapshot()
        preparations = meter.preparations
      }
    }
  }
}
