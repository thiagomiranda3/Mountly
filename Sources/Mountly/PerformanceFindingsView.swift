import MountCore
import SwiftUI

struct PerformanceFindingsView: View {
  let sample: VolumeHealth
  let free: Int64?
  let pressure: Bool
  let bandwidth: Int

  private func measured(_ count: Int, _ time: Int64) -> String {
    String(format: "%.1f ms", Double(time) / 1000) + " · " + String(count) + " " + L("amostras")
  }
  private func text(_ finding: VolumeHealth.Finding) -> String {
    switch finding {
    case .lowSpace(let free):
      return L("Pouco espaço para cópias locais") + " · "
        + ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
    case .memoryPressure: return L("Pressão de memória. As leituras opcionais foram reduzidas.")
    case .failures(let count): return L("Falhas consecutivas") + " · " + String(count)
    case .read(let phase, let count, let time):
      let label =
        switch phase {
        case .lookup: L("Resolução do nome do servidor")
        case .connection: L("Abertura da conexão")
        case .negotiation: L("Negociação do protocolo")
        case .response: L("Espera pelo primeiro byte após a conexão. Inclui rede e servidor.")
        case .cache: L("Leitura e verificação do cache no Mac")
        }
      return label + " " + measured(count, time)
    case .write(let phase, let count, let time):
      return phase.title + " · " + measured(count, time)
    case .throughput(let count, let rate, let limited):
      let label =
        limited
        ? L("Leitura com limite de banda configurado")
        : L("Recebimento de dados, incluindo espera local")
      return label + " · " + ByteCountFormatter.string(fromByteCount: rate, countStyle: .file)
        + "/s · " + String(count) + " " + L("amostras")
    case .insufficient: return L("Amostras insuficientes. Use o volume e atualize os contadores.")
    case .noPersistentDelay: return L("Sem atraso recorrente nas etapas medidas.")
    }
  }

  var body: some View {
    DisclosureGroup(L("Onde o volume demora")) {
      VStack(alignment: .leading, spacing: 5) {
        let hints = sample.findings(free: free, pressure: pressure, bandwidth: bandwidth)
        ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
          Text(text(hint)).fixedSize(horizontal: false, vertical: true)
        }
        Text(
          L("Médias desde a montagem. Arquivos grandes e limites de banda também afetam os tempos.")
        )
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}
