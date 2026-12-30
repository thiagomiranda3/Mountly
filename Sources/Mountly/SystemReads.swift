import MountCore
import SwiftUI

/// The system may be previewing, copying or indexing. A file size is not
/// a progress target for these reads and the destination is unknown.
struct SystemReads: View {
  let name: String
  let meter: ReadActivity
  var readOnlyDisk = false
  var supportsVerifiedCopy = true
  @State private var sample: ReadActivity.Snapshot?
  @State private var issue: ReadActivity.Interruption?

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

  private func guidance(_ issue: ReadActivity.Interruption) -> String {
    switch issue.cause {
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

  func interrupted(_ issue: ReadActivity.Interruption) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Label(L("Leitura interrompida"), systemImage: "exclamationmark.triangle")
          .font(.subheadline.bold()).foregroundStyle(.orange)
        Spacer()
        Text(issue.date, style: .time).font(.caption).foregroundStyle(.secondary)
        Button {
          meter.dismiss(issue.id)
        } label: {
          Image(systemName: "xmark.circle")
        }
        .buttonStyle(.borderless).help(L("Dispensar aviso de leitura"))
        .accessibilityLabel(L("Dispensar aviso de leitura"))
      }
      Text([name, issue.filename].compactMap { $0 }.joined(separator: " · "))
        .lineLimit(1).truncationMode(.middle).font(.caption.bold())
      Text(guidance(issue)).font(.caption).fixedSize(horizontal: false, vertical: true)
    }
    .padding(9).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    .padding(.bottom, 6)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let issue { interrupted(issue) }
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
    }.task(id: ObjectIdentifier(meter)) {
      sample = nil
      issue = nil
      for await _ in meter.events() {
        if Task.isCancelled { return }
        sample = meter.snapshot()
        issue = meter.interruption
      }
    }
  }
}
