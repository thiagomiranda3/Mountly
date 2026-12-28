import MountCore
import SwiftUI

struct S3EstimateView: View {
  let storage: Storage
  let close: () -> Void
  @State private var rates: [String: String]
  @State private var usage: S3Usage
  @State private var saved = false

  init(storage: Storage, close: @escaping () -> Void) {
    self.storage = storage
    self.close = close
    _usage = State(initialValue: storage.usage)
    _rates = State(
      initialValue: Manager.defaults.dictionary(forKey: storage.profile.priceKey)
        as? [String: String] ?? [:])
  }
  private func name(_ unit: S3Usage.Unit) -> String {
    switch unit {
    case .reads: "GET / HEAD"
    case .writes: "PUT / POST / COPY"
    case .lists: "LIST"
    case .deletes: "DELETE"
    case .received: L("Recebido")
    case .sent: L("Enviado")
    case .other: L("Outros")
    }
  }
  private func count(_ unit: S3Usage.Unit) -> String {
    let n = usage.counts[unit] ?? 0
    if unit == .sent || unit == .received {
      return ByteCountFormatter.string(fromByteCount: n, countStyle: .decimal)
    }
    return n.formatted()
  }
  var body: some View {
    let estimate = usage.estimate(rates)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        icon("chevron.backward", L("Voltar"), close)
        Text(L("Estimativa S3")).font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar contadores")) { usage = storage.usage }
      }
      Text(
        usage.since.formatted(date: .numeric, time: .standard) + " → "
          + usage.until.formatted(date: .numeric, time: .standard)
      )
      .font(.caption).foregroundStyle(.secondary)
      HStack {
        Button(L("Iniciar período")) {
          storage.setBillingStart(now: true)
          usage = storage.usage
        }
        Button(L("Desde a montagem")) {
          storage.setBillingStart(now: false)
          usage = storage.usage
        }
        .disabled(!usage.custom)
      }.controlSize(.small)
      Divider()
      Text(
        L("Tarifas em USD por mil requisições ou por GB decimal. Deixe em branco se não souber.")
      )
      .font(.caption)
      ForEach(S3Usage.Unit.allCases, id: \.self) { unit in
        if unit != .other || (usage.counts[unit] ?? 0) > 0 {
          HStack {
            Text(name(unit)).font(.callout)
            Spacer()
            Text(count(unit)).monospacedDigit().font(.caption)
            TextField(
              "—",
              text: Binding(
                get: { rates[unit.rawValue] ?? "" },
                set: {
                  rates[unit.rawValue] = $0
                  saved = false
                })
            ).textFieldStyle(.roundedBorder).frame(width: 92)
              .accessibilityLabel(name(unit))
              .overlay(
                RoundedRectangle(cornerRadius: 5).stroke(
                  estimate.invalid.contains(unit)
                    ? Color.red : estimate.missing.contains(unit) ? Color.orange : Color.clear))
          }
        }
      }
      Divider()
      if let subtotal = estimate.subtotal {
        Text(
          (estimate.missing.isEmpty ? L("Estimativa S3") : L("Subtotal conhecido")) + " · USD "
            + subtotal.formatted(.number.precision(.significantDigits(1...10)))
        )
        .font(.headline).textSelection(.enabled)
      } else {
        Text(L("Sem estimativa")).font(.headline)
      }
      if !estimate.invalid.isEmpty {
        Text(L("Use valores positivos ou zero, sem separador de milhar.")).font(.caption)
          .foregroundStyle(.red)
      } else if !estimate.missing.isEmpty {
        Text(L("Faltam tarifas para parte do uso.")).font(.caption).foregroundStyle(.orange)
      }
      Text(L("Inclui tentativas. Não inclui armazenamento, impostos, franquias ou descontos."))
        .font(.caption).foregroundStyle(.secondary)
      Button(saved ? L("Tarifas salvas") : L("Salvar tarifas")) {
        Manager.defaults.set(rates, forKey: storage.profile.priceKey)
        saved = true
      }.disabled(!estimate.invalid.isEmpty || saved)
    }
  }
}
