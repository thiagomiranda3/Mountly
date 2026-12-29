import MountCore
import SwiftUI

struct VolumeHealthView: View {
  let storage: Storage
  let pending: Int?
  let showPending: () -> Void
  @State private var sample: VolumeHealth
  @State private var reservations: Int
  @State private var free: Int64?
  @State private var copied = false
  @State private var pricing = false
  @State private var pressure = false

  init(storage: Storage, pending: Int?, showPending: @escaping () -> Void) {
    self.storage = storage
    self.pending = pending
    self.showPending = showPending
    _sample = State(initialValue: storage.transportHealth)
    _reservations = State(initialValue: storage.activeReservations)
  }

  private func refresh() {
    copied = false
    sample = storage.transportHealth
    pressure = storage.memoryPressure
    reservations = storage.activeReservations
    let available = try? URL.applicationSupportDirectory.resourceValues(forKeys: [
      .volumeAvailableCapacityKey
    ]).volumeAvailableCapacity
    free = available.map(Int64.init)
  }
  private func metric(_ label: String, _ value: String) -> some View {
    HStack {
      Text(label).foregroundStyle(.secondary)
      Spacer()
      Text(value).monospacedDigit()
    }
  }
  private func date(_ value: Date?) -> String {
    value?.formatted(date: .numeric, time: .standard) ?? "—"
  }
  var body: some View {
    if pricing {
      S3EstimateView(storage: storage) { pricing = false }
    } else {
      diagnostics
    }
  }
  private var diagnostics: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        Label(L("Saúde do volume"), systemImage: "stethoscope").font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar contadores"), refresh)
      }
      PerformanceFindingsView(
        sample: sample, free: free, pressure: pressure, bandwidth: storage.profile.bandwidth)
      metric(L("Último sucesso"), date(sample.lastSuccess))
      metric(
        L("Primeiro byte"),
        sample.firstByteUS.map { String(format: "%.1f ms", Double($0) / 1000) } ?? "—")
      metric(L("Última falha"), date(sample.lastFailure))
      metric(L("Falhas na sessão"), sample.failures.formatted())
      metric(L("Reservas locais ativas"), reservations.formatted())
      if storage.profile.kind.usesRename {
        metric(L("Código da conexão"), storage.profile.writerCode)
      }
      metric(L("Pendências"), pending?.formatted() ?? L("Indisponível"))
      metric(
        L("Livre no Mac"),
        free.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
      Divider()
      metric(L("Requisições"), sample.requests.formatted())
      if !sample.operations.isEmpty {
        Text(
          sample.operations.keys.sorted().map { $0 + " " + String(sample.operations[$0] ?? 0) }
            .joined(separator: "  ·  ")
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      if !sample.writes.isEmpty {
        DisclosureGroup(L("Etapas do envio")) {
          VStack(alignment: .leading, spacing: 3) {
            Text(L("Média e máxima em milissegundos")).foregroundStyle(.secondary)
            ForEach(VolumeHealth.WritePhase.allCases, id: \.self) { phase in
              if let item = sample.writes[phase] {
                metric(
                  phase.title,
                  String(
                    format: "%.1f  /  %.1f", Double(item.meanUS) / 1000,
                    Double(item.slowestUS) / 1000))
              }
            }
          }
        }.font(.caption)
      }
      if !sample.latency.isEmpty {
        DisclosureGroup(L("Duração por operação")) {
          VStack(alignment: .leading, spacing: 3) {
            Text(L("Média e máxima em milissegundos")).foregroundStyle(.secondary)
            ForEach(sample.latency.keys.sorted(), id: \.self) { key in
              if let item = sample.latency[key] {
                metric(
                  key,
                  String(
                    format: "%.1f  /  %.1f", Double(item.meanUS) / 1000,
                    Double(item.slowestUS) / 1000))
              }
            }
          }
        }.font(.caption)
      }
      metric(
        L("Recebido"),
        ByteCountFormatter.string(fromByteCount: sample.downloaded, countStyle: .file))
      metric(
        L("Enviado"), ByteCountFormatter.string(fromByteCount: sample.uploaded, countStyle: .file))
      if pending != 0 {
        Button(L("Abrir pasta de recuperação"), action: showPending)
      } else if sample.consecutiveFailures > 0 {
        Text(L("Verifique a conexão antes de tentar novamente.")).font(.caption).foregroundStyle(
          .orange)
      }
      Text(L("Desde a montagem. Atualize para ver os valores atuais.")).font(.caption)
        .foregroundStyle(.secondary)
      HStack {
        if storage.profile.kind == .s3 {
          Button(L("Estimativa S3")) { pricing = true }
        }
        Button(copied ? L("Diagnóstico copiado") : L("Copiar diagnóstico")) {
          let report = sample.report(
            storage.profile.kind, reservations: reservations, pending: pending, freeBytes: free)
          NSPasteboard.general.clearContents()
          copied = NSPasteboard.general.setString(report, forType: .string)
        }
      }.controlSize(.small)
    }.onAppear { refresh() }
  }
}

extension VolumeHealth.WritePhase {
  var title: String {
    switch self {
    case .staging: L("Conferência local")
    case .preflight: L("Reserva e validação")
    case .publication: L("Publicação")
    case .verification: L("Confirmação remota")
    }
  }
}
