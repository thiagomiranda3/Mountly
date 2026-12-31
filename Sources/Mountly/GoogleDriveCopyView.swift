import MountCore
import SwiftUI

struct GoogleDriveCopyView: View {
  @ObservedObject var flow: GoogleDriveCopyWindow

  private var changeFile: (() -> Void)? {
    guard case .selection = flow.step else { return nil }
    return { flow.choose() }
  }

  var body: some View {
    CloudCopyPanel(flow: flow, title: L("Cópia no Google Drive"), changeFile: changeFile) {
      switch flow.step {
      case .selection: form
      case .review(let permit): review(permit)
      case .result(let result, let id): outcome(result, id)
      case .checked(let result, let id): checked(result, id)
      }
    } actions: {
      HStack {
        Button(L("Fechar")) { flow.window.performClose(nil) }.keyboardShortcut(.cancelAction)
        Spacer()
        switch flow.step {
        case .selection:
          Button(L("Autorizar e revisar…")) { flow.authorize() }
            .disabled(!flow.canAuthorize).keyboardShortcut(.defaultAction)
        case .review:
          Button(L("Voltar")) { flow.goBack() }
          Button(L("Enviar cópia")) { flow.confirm() }.buttonStyle(.borderedProminent)
        case .result(.uncertain, _):
          Button(L("Autorizar e conferir…")) { flow.checkAttempt() }
            .buttonStyle(.borderedProminent).disabled(flow.registration == nil)
        case .result, .checked:
          Button(L("Nova cópia")) { flow.goBack() }
        }
      }
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
      horizontal: false, vertical: true)
  }

  private var form: some View {
    VStack(alignment: .leading, spacing: 12) {
      if flow.selection == nil {
        Button(L("Escolher arquivo…")) { flow.choose() }
        note(L("Escolha um arquivo de 1 byte a 1 GiB para enviar ao Google Drive."))
      } else {
        LabeledContent(L("Nome em Meu Drive")) {
          TextField(L("Nome em Meu Drive"), text: $flow.name).labelsHidden().privacySensitive()
        }
        if !GoogleDriveCopyPermit.validName(flow.name) {
          note(L("Escolha um nome de arquivo visível, sem barras nem espaços nas pontas."))
        }
      }
      DriveRegistrationField(flow: flow)
      if flow.sameFile {
        Text(GoogleDriveClient.selectedRegistration.localizedDescription)
          .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
      }
      note(
        L(
          "O volume continua somente leitura. A autorização drive.file permite acessar arquivos criados ou abertos com este aplicativo. O Mountly usa o acesso uma vez."
        ))
      note(
        L(
          "O Google Drive aceita nomes repetidos. Confira a conta e o nome antes de enviar uma nova cópia."
        ))
      Link(
        L("Como configurar"),
        destination: URL(
          string: "https://github.com/thiagomiranda3/Mountly#enviar-uma-c%C3%B3pia-ao-google-drive")!
      )
    }
  }

  private func destination(_ name: String, _ id: String) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      Label(L("Meu Drive"), systemImage: "folder").fontWeight(.semibold)
      Label(name, systemImage: "doc").lineLimit(2).truncationMode(.middle).privacySensitive()
      HStack(spacing: 5) {
        Text(L("ID do arquivo")).font(.caption).foregroundStyle(.secondary)
        Text(id).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
          .textSelection(.enabled).privacySensitive()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
  }

  private func review(_ permit: GoogleDriveCopyPermit) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      destination(permit.name, permit.fileID)
      note(
        L(
          "Este ID foi reservado para uma nova cópia. Outros arquivos com o mesmo nome serão preservados."
        ))
      note(
        L(
          "A conferência baixa a cópia inteira. Etiquetas e outros atributos do Mac ficam no original."
        ))
      note(
        L(
          "Se faltar a confirmação do envio, o Mac guarda uma referência para conferir a tentativa mais tarde."
        ))
    }
  }

  @ViewBuilder private func outcome(_ result: GoogleDriveCopyPermit.Outcome, _ id: String)
    -> some View
  {
    destination(flow.name, id)
    switch result {
    case .created:
      Label(L("Cópia criada e conferida"), systemImage: "checkmark.circle.fill").foregroundStyle(
        .green)
    case .matchingWithoutReceipt:
      Label(L("Conteúdo conferido sem confirmação da criação"), systemImage: "checkmark.circle")
      note(L("O conteúdo deste ID corresponde à tentativa. O Mountly não repetiu o envio."))
    case .uncertain:
      Label(L("Não foi possível confirmar a cópia."), systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
      if flow.detached {
        note(L("Guarde o original. O Mountly não repetiu o envio."))
        note(flow.previousAttemptsHint)
      } else {
        note(
          L(
            "Mantenha o original. Autorize uma nova leitura deste ID ou abra Tentativas anteriores mais tarde. Nenhum envio será repetido."
          ))
        DriveRegistrationField(flow: flow)
      }
    }
  }

  @ViewBuilder private func checked(_ result: GoogleDriveCopyPermit.Comparison, _ id: String)
    -> some View
  {
    destination(flow.name, id)
    if result == .matches {
      Label(L("Conteúdo igual ao da tentativa"), systemImage: "checkmark.circle")
      note(L("O conteúdo deste ID corresponde à tentativa. O Mountly não repetiu o envio."))
    } else {
      Label(L("Conteúdo diferente do enviado"), systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
      note(L("Preserve as duas versões. Nenhum arquivo foi alterado durante a conferência."))
    }
  }
}

struct DriveRegistrationField: View {
  @ObservedObject var flow: GoogleDriveCopyWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(L("Cliente OAuth para computador")).font(.callout.weight(.semibold))
        Spacer()
        Button(flow.registration == nil ? L("Escolher JSON…") : L("Trocar JSON…")) {
          flow.choose(json: true)
        }
      }
      if let registration = flow.registration {
        Text(registration.id).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
          .textSelection(.enabled).privacySensitive()
      }
    }
  }
}
