import MountCore
import SwiftUI

struct S3ClassPicker: View {
  @Binding var profile: Profile
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker(L("Novos arquivos"), selection: $profile.s3Class) {
        Text(L("Padrão do bucket")).tag(S3StorageClass?.none)
        ForEach(S3StorageClass.allCases, id: \.self) { value in
          Text(value.rawValue).tag(Optional(value))
        }
      }.onChange(of: profile.s3Class) { _, _ in profile.changeClassOnReplacement = nil }
      if profile.s3Class != nil {
        Toggle(
          L("Aplicar também nas substituições"),
          isOn: Binding(
            get: { profile.changeClassOnReplacement == true },
            set: { profile.changeClassOnReplacement = $0 }
          ))
        Text(
          L(
            "Verifique os custos de leitura, monitoramento e permanência mínima. Uma classe incompatível pode interromper o envio. Não haverá nova tentativa automática."
          )
        )
        .font(.caption).fixedSize(horizontal: false, vertical: true).foregroundStyle(.orange)
      }
      Text(
        L(
          "Por padrão, substituições mantêm a classe anterior. Cópias e renomeações dentro do S3 mantêm a classe da origem."
        )
      )
      .font(.caption).fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
    }
  }
}

struct S3ClassDetails: View {
  @ObservedObject var model: Manager
  let storage: Storage
  let path: String
  let entry: Entry
  let close: () -> Void
  @State private var value: S3ObjectInfo?
  @State private var days = 1
  @State private var tier = RestoreTier.standard
  @State private var sending = false
  @State private var receipt: String?
  @State private var error: String?
  @State private var refresh = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        icon("chevron.backward", L("Voltar"), close)
        Text(L("Armazenamento no S3")).font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar")) { refresh += 1 }
          .disabled(sending || (value == nil && error == nil))
      }
      Text(path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
      if let error {
        Text(error).font(.callout).foregroundStyle(.orange)
      } else if let value {
        LabeledContent(L("Classe atual"), value: value.storageClass)
        if let version = value.version {
          Text(L("Versão") + " · " + version).lineLimit(1).truncationMode(.middle).help(version)
        }
        if value.protected {
          Text(
            L(
              "Proteção detectada. O Mountly bloqueia substituição, cópia interna, movimentação e exclusão."
            )
          ).font(.caption).foregroundStyle(.orange)
        }
        if let mode = value.retention {
          Text("Object Lock · " + mode + " " + (value.retainUntil ?? "")).foregroundStyle(.orange)
        }
        if let legal = value.legalHold { Text("Legal hold · " + legal) }
        switch value.state {
        case .online: EmptyView()
        case .archived:
          if let receipt {
            Text(receipt).foregroundStyle(.orange)
          } else if value.canRequest && storage.profile.canWrite {
            restoreForm(value)
          } else {
            Text(
              L(
                "Arquivado. Para solicitar, use um volume de rede com escrita e uma versão identificável do Glacier ou Deep Archive."
              ))
          }
        case .restoring: Text(L("Restauração em andamento. Atualize para consultar."))
        case .available(let deadline): Text(L("Cópia disponível até") + " " + deadline)
        case .unknown: Text(L("Não foi possível confirmar o estado da restauração."))
        }
      } else {
        ProgressView().controlSize(.small)
      }
    }.font(.callout).task(id: refresh) {
      error = nil
      value = nil
      do {
        let current = try await storage.objectInfo(path, entry: entry)
        try Task.checkCancellation()
        value = current
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }

  private var id: UUID { storage.profile.id }
  private var free: Bool {
    model.bridges[id]?.storage === storage && model.working[id] == nil
      && model.copies[id] == nil && model.transfers[id] == nil
  }

  @ViewBuilder private func restoreForm(_ info: S3ObjectInfo) -> some View {
    Picker(L("Recuperação"), selection: $tier) {
      ForEach(RestoreTier.allCases, id: \.self) { Text($0.rawValue).tag($0) }
    }.pickerStyle(.segmented)
    let estimate =
      info.deep
      ? (tier == .standard ? "≤ 12 h" : "≤ 48 h")
      : (tier == .standard ? "3–5 h" : "5–12 h")
    Text(L("Prazo típico na AWS") + " · " + estimate).font(.caption)
    Stepper(L("Dias de acesso") + " · " + String(days), value: $days, in: 1...30)
    Text(L("A solicitação, a recuperação e o armazenamento temporário podem gerar cobranças."))
      .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    Button(L("Solicitar restauração…")) { confirm(info) }.disabled(!free)
  }

  private func confirm(_ info: S3ObjectInfo) {
    guard free, let version = info.version else { return }
    do { try storage.checkSession(info.session) } catch {
      self.error = error.localizedDescription
      return
    }
    let tier = self.tier, days = self.days
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = L("Solicitar restauração no S3?")
    let size = ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
    alert.informativeText = [
      storage.profile.bucket + "/" + storage.profile.root.appendingRemote(path),
      L("Versão") + " · " + version, size + " · " + tier.rawValue,
      L("Dias de acesso") + " · " + String(days),
      L("A solicitação, a recuperação e o armazenamento temporário podem gerar cobranças."),
    ].joined(separator: "\n")
    alert.addButton(withTitle: L("Cancelar"))
    alert.addButton(withTitle: L("Solicitar restauração"))
    guard alert.runModal() == .alertSecondButtonReturn, free else { return }
    sending = true
    model.working[id] = L("Solicitando restauração…")
    Task { [tier, days] in
      defer {
        model.working[id] = nil
        sending = false
      }
      // Preflight failures allow a fresh inspection. Keep the receipt
      // after an ambiguous response so refreshing cannot repeat the POST.
      do { try storage.checkSession(info.session) } catch {
        self.error = error.localizedDescription
        return
      }
      do {
        try await storage.restore(info, days: days, tier: tier)
        let accepted = L("Pedido aceito. Atualize para consultar a disponibilidade.")
        receipt = accepted
        model.remember(accepted + " · " + path)
      } catch {
        receipt = error.localizedDescription
        model.alert = error.localizedDescription
      }
    }
  }
}
