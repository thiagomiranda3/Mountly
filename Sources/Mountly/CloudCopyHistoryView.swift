import MountCore
import SwiftUI

struct CloudCopyHistoryButton: View {
  @ObservedObject var flow: CloudCopyWindow

  var body: some View {
    Button {
      flow.browseHistory()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "clock.arrow.circlepath")
        Text(L("Tentativas anteriores"))
        if let count = flow.previousCount, count > 0 {
          Text(count, format: .number)
            .font(.caption.weight(.semibold)).monospacedDigit()
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
        }
      }
    }.disabled(flow.working)
      .task { await flow.updatePreviousCount() }
  }
}

struct CloudCopyHistoryView: View {
  @ObservedObject var flow: CloudCopyWindow
  let history: CloudCopyHistory

  var body: some View {
    if let record = history.record {
      details(record)
    } else {
      records(history.page)
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func records(_ page: BatchReceipts.HistoryPage) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(L("Tentativas anteriores"), systemImage: "clock.arrow.circlepath")
          .font(.headline)
        Spacer()
        if page.total > BatchReceipts.HistoryPage.limit {
          Text("\(page.first)–\(page.last) / \(page.total)").foregroundStyle(.secondary)
            .monospacedDigit()
        }
        Button {
          flow.browseHistory(page.index)
        } label: {
          Image(systemName: "arrow.clockwise")
        }.help(L("Recarregar")).accessibilityLabel(L("Recarregar"))
      }
      if page.total == 0 {
        note(L("Nenhum registro de cópia nesta conexão."))
      } else {
        note(L("Escolha a data do envio. Abrir um registro não faz uma consulta remota."))
        ForEach(page.records) { row in
          HStack(spacing: 10) {
            Image(systemName: row.recognized ? "doc" : "exclamationmark.triangle")
              .foregroundStyle(.secondary)
            if row.recognized {
              VStack(alignment: .leading, spacing: 2) {
                Text(row.date.formatted(date: .abbreviated, time: .standard))
                  .monospacedDigit().lineLimit(1)
                if page.total > 1 {
                  Text(String(row.id.lastPathComponent.prefix(8)))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .accessibilityLabel(L("ID do registro"))
                    .accessibilityValue(String(row.id.lastPathComponent.prefix(8)))
                }
              }
            } else {
              Text(L("Registro incompleto."))
            }
            Spacer()
            Button(L("Ver registro")) { flow.openRecord(row) }.disabled(!row.recognized)
          }
          if row.id != page.records.last?.id { Divider() }
        }
      }
    }
  }

  private func details(_ record: CloudCopyRecord) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 7) {
        HStack {
          Label(record.name, systemImage: "doc").fontWeight(.medium)
            .lineLimit(2).truncationMode(.middle).privacySensitive()
          Spacer()
          Text(ByteCountFormatter.string(fromByteCount: record.size, countStyle: .file))
            .foregroundStyle(.secondary)
        }
        if let id = record.fileID {
          Text(id).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
            .textSelection(.enabled).privacySensitive().accessibilityLabel(L("ID do arquivo"))
            .accessibilityValue(id)
        } else if let folder = record.folderName {
          Label(folder, systemImage: "folder").lineLimit(2).truncationMode(.middle)
            .privacySensitive()
        }
        HStack {
          Text(record.date.formatted(date: .abbreviated, time: .standard))
            .font(.callout)
          Spacer()
          if history.page.total > 1 {
            Text(String(record.id.uuidString.prefix(8)))
              .font(.caption.monospaced()).accessibilityLabel(L("ID do registro"))
              .accessibilityValue(String(record.id.uuidString.prefix(8)))
          }
        }.foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
      if let google = flow as? GoogleDriveCopyWindow {
        DriveRegistrationField(flow: google)
      } else if let one = flow as? OneDriveCopyWindow {
        PreviousOneDriveClient(flow: one)
      }
      if let result = history.result {
        comparison(result)
      } else if flow.connection.kind == .dropbox {
        note(
          L(
            "A conferência usa a permissão de leitura desta conta e pode baixar o arquivo inteiro. Nenhum envio será repetido."
          ))
      } else {
        note(
          L(
            "Use o mesmo aplicativo da tentativa. A conferência pode baixar o arquivo inteiro. Nenhum envio será repetido."
          ))
      }
    }
  }

  @ViewBuilder private func comparison(_ result: CloudCopyHistory.Result) -> some View {
    switch result {
    case .matches:
      Label(L("Conteúdo igual ao da tentativa"), systemImage: "checkmark.circle")
        .foregroundStyle(.green)
      note(L("O conteúdo confere. Outra pessoa pode ter criado a cópia."))
    case .different:
      Label(L("Conteúdo diferente do enviado"), systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
      note(L("Preserve as duas versões. Nenhum arquivo foi alterado durante a conferência."))
    case .changed:
      note(L("O arquivo mudou durante a conferência. Confira novamente."))
    case .missing:
      note(L("Arquivo não encontrado. Mantenha o original e confira a conta de destino."))
    case .unavailable:
      note(
        L("O ID não está acessível. Pode ter havido uma mudança de permissão. Mantenha o original.")
      )
    }
  }
}

private struct PreviousOneDriveClient: View {
  @ObservedObject var flow: OneDriveCopyWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(L("Aplicativo registrado na Microsoft")).font(.callout.weight(.semibold))
      TextField(L("ID do aplicativo (cliente)"), text: $flow.clientID).privacySensitive()
      if !flow.clientID.isEmpty && !OneDriveCopyLogin.accepts(flow.clientID) {
        Text(L("Informe apenas o ID no formato UUID. Não use uma senha ou chave secreta."))
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

struct CloudCopyHistoryActions: View {
  @ObservedObject var flow: CloudCopyWindow
  let history: CloudCopyHistory

  var body: some View {
    HStack {
      Button(L("Voltar")) { flow.closeHistory() }.keyboardShortcut(.cancelAction)
      Spacer()
      if history.record != nil {
        Button {
          flow.removeRecord()
        } label: {
          Image(systemName: "trash")
        }.help(L("Mover registro para o Lixo…")).accessibilityLabel(
          L("Mover registro para o Lixo…"))
        Button(flow.historyAction) { flow.checkRecord() }
          .disabled(!flow.canCheckRecord).buttonStyle(.borderedProminent)
      } else if history.page.index > 0 || history.page.last < history.page.total {
        Button(L("Anterior")) { flow.browseHistory(history.page.index - 1) }
          .disabled(history.page.index == 0)
        Button(L("Próxima")) { flow.browseHistory(history.page.index + 1) }
          .disabled(history.page.last >= history.page.total)
      }
    }
  }
}
