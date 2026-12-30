import MountCore
import SwiftUI

struct OfflineDetail: View {
  let name: String
  let value: String

  init(_ name: String, _ value: String) {
    self.name = name
    self.value = value
  }

  var body: some View {
    HStack {
      Text(name).foregroundStyle(.secondary).fixedSize()
      Spacer(minLength: 12)
      Text(verbatim: value).monospacedDigit().lineLimit(2).truncationMode(.middle)
        .multilineTextAlignment(.trailing)
    }
    .accessibilityElement(children: .combine)
  }
}

struct OfflineAuditPane: View {
  @ObservedObject var model: Manager
  let id: UUID
  let session: EditSession
  let selection: Set<String>?
  let plan: EditSession.OfflinePlan
  let dismiss: () -> Void

  enum Result {
    case verified(Date)
    case problem(String)
  }
  @State var result: Result?
  @State private var request: UUID?
  @State private var sample: EditSession.OfflineAudit?

  private var busy: Bool {
    model.working[id] != nil || model.copies[id] != nil || model.secondaryCopies[id] != nil
  }

  private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Conferir originais no Mac")).font(.headline)
        Spacer()
        if request != nil {
          Button(L("Cancelar")) {
            request = nil
            sample = nil
          }
        } else {
          Button(L("Voltar"), action: dismiss)
        }
      }
      OfflineDetail(L("Escopo"), selection == nil ? L("Todo o disco") : L("Seleção"))
      OfflineDetail(L("Arquivos com conteúdo"), plan.storedCount.formatted())
      OfflineDetail(L("Leitura local"), size(plan.storedBytes))

      if request != nil {
        let bytes = sample?.bytes ?? 0
        ProgressView(value: Double(bytes), total: Double(max(1, plan.storedBytes)))
        HStack {
          Text(L("Conferindo os blocos…"))
          Spacer()
          Text(size(bytes) + " / " + size(plan.storedBytes)).monospacedDigit()
        }.font(.caption)
      } else {
        switch result {
        case .verified(let date):
          Label(L("Originais e blocos conferidos"), systemImage: "checkmark.circle.fill")
            .foregroundStyle(.teal)
          OfflineDetail(L("Última conferência"), date.formatted(date: .numeric, time: .standard))
            .font(.caption)
        case .problem(let message):
          Text(verbatim: message).foregroundStyle(.orange).textSelection(.enabled)
            .lineLimit(6).truncationMode(.middle).help(message)
          Button(L("Mostrar dados do disco")) { model.showDisk(id) }.buttonStyle(.link)
        case nil: EmptyView()
        }
      }
      Text(
        L(
          "Lê os originais guardados no Mac e confere os blocos usados pelo Finder. Não acessa o servidor nem verifica os rascunhos."
        )
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if request == nil {
        Button(result == nil ? L("Conferir agora") : L("Conferir novamente")) {
          result = nil
          sample = nil
          request = UUID()
        }.buttonStyle(.borderedProminent).disabled(busy)
      }
    }
    .task(id: request) { [request] in
      guard let request else { return }
      defer { if self.request == request { self.request = nil } }
      guard !busy, let instance = model.mountInstances[id], model.bridges[id]?.edits === session
      else {
        result = .problem(L("O disco está ocupado ou indisponível. Tente novamente."))
        return
      }
      let updates = LatestUpdate<EditSession.OfflineAudit>(spacingMS: 150) { value in
        if self.request == request { sample = value }
      }
      defer { updates.finish() }
      do {
        _ = try await session.auditOffline(
          selection: selection, plan: plan, progress: updates.submit)
        try Task.checkCancellation()
        guard self.request == request, model.mountInstances[id] == instance,
          model.bridges[id]?.edits === session
        else { return }
        result = .verified(Date())
      } catch {
        if self.request == request && !Task.isCancelled {
          result = .problem(error.localizedDescription)
        }
      }
    }
    .onChange(of: busy) { _, now in
      if now && request != nil {
        request = nil
        result = .problem(L("O disco está ocupado ou indisponível. Tente novamente."))
      }
    }
    .onDisappear { request = nil }
  }
}
