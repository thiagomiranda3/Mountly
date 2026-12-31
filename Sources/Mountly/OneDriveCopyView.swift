import MountCore
import SwiftUI

struct OneDriveCopyView: View {
  @ObservedObject var flow: OneDriveCopyWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        Image(systemName: "cloud").font(.title).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 3) {
          Text(L("Cópia no OneDrive")).font(.headline)
          Text(flow.address.isEmpty ? flow.connection.name : flow.address)
            .lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary).privacySensitive()
        }
        Spacer()
        Text(L("Experimental")).font(.caption).foregroundStyle(.secondary)
      }
      Divider()
      Group {
        if let file = flow.selection {
          HStack(spacing: 9) {
            Image(systemName: "doc")
            Text(file.name).lineLimit(2).truncationMode(.middle).privacySensitive()
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
              .foregroundStyle(.secondary)
            if case .selection = flow.step {
              Button(L("Trocar…")) { flow.choose() }
            }
          }
        }
        switch flow.step {
        case .selection: form
        case .review(let permit, let name): review(permit, name)
        case .result(let state): result(state)
        case .comparison(let state): comparison(state)
        case .checkedAttempt(let state): comparison(state, attempted: true)
        }
      }.disabled(flow.working)
      if !flow.issue.isEmpty {
        Text(flow.issue).foregroundStyle(.red).font(.callout).fixedSize(
          horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      if flow.working {
        HStack {
          if let progress = flow.fraction {
            ProgressView(value: progress).frame(width: 76).accessibilityLabel(flow.activity)
            Text(progress, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
              .monospacedDigit().font(.caption).frame(width: 40, alignment: .trailing)
              .accessibilityHidden(true)
          } else {
            ProgressView().controlSize(.small)
          }
          Text(flow.activity).font(.callout).lineLimit(2)
          Spacer()
          Button(L("Cancelar")) { flow.stop() }.disabled(flow.stopping)
        }
      } else {
        actions
      }
    }
    .padding(22)
    .frame(
      minWidth: 500, idealWidth: 510, maxWidth: .infinity, minHeight: 440, alignment: .topLeading)
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
      horizontal: false, vertical: true)
  }

  private var form: some View {
    VStack(alignment: .leading, spacing: 10) {
      if flow.selection != nil {
        LabeledContent(L("Nome no OneDrive")) {
          TextField(L("Nome no OneDrive"), text: $flow.name).labelsHidden().privacySensitive()
        }
        if !OneDriveCopyPermit.validName(flow.name) {
          note(L("Use um nome visível, sem barras, caracteres reservados ou espaços nas pontas."))
        }
      } else {
        Label(L("Um arquivo local de 1 byte a 1 GiB"), systemImage: "doc")
        note(
          L(
            "Envie uma cópia nova ou confira uma cópia existente. O volume no Finder continua em leitura."
          ))
      }
      Divider()
      HStack {
        Text(L("Aplicativo registrado na Microsoft")).font(.subheadline).fontWeight(.medium)
        Spacer()
        Toggle(L("Lembrar ID neste Mac"), isOn: $flow.rememberID).toggleStyle(.checkbox)
          .help(L("Guarda apenas o ID público para esta conexão após a autorização."))
      }
      TextField(L("ID do aplicativo (cliente)"), text: $flow.clientID).privacySensitive()
      if !flow.clientID.isEmpty && !OneDriveCopyLogin.accepts(flow.clientID) {
        note(L("Informe apenas o ID no formato UUID. Não use uma senha ou chave secreta."))
      }
      HStack {
        Text(OneDriveCopyLogin.callback).font(.caption.monospaced()).textSelection(.enabled)
          .help(L("Endereço de retorno para o registro do aplicativo"))
        Spacer()
        Link(
          L("Como configurar"),
          destination: URL(
            string: "https://github.com/thiagomiranda3/Mountly#enviar-uma-c%C3%B3pia-ao-onedrive")!)
      }
      note(
        L(
          "A autorização permite ler e gravar na pasta do aplicativo. A Microsoft poderá criá-la em Apps ao consultar, mesmo se você só for conferir."
        ))
      note(
        L("O Mountly usa esse acesso uma vez e não o salva. Você confirma o envio na próxima tela.")
      )
    }
  }

  private func review(_ permit: OneDriveCopyPermit, _ target: String) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      GroupBox {
        VStack(alignment: .leading, spacing: 8) {
          Text(L("Destino no OneDrive")).font(.headline)
          Label(permit.folderName, systemImage: "folder").privacySensitive()
          Label(target, systemImage: "doc").lineLimit(3).truncationMode(.middle).privacySensitive()
          Text(permit.application).font(.caption.monospaced()).foregroundStyle(.secondary)
        }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
      }
      note(
        L(
          "Se o nome já existir, o envio será recusado. Apenas o conteúdo será copiado. Etiquetas e outros atributos do Mac ficam no original."
        ))
      note(
        L(
          "Ao enviar, o Mountly também baixa a cópia para verificar os bytes. Só conferir pode baixar o arquivo inteiro, sem enviá-lo."
        ))
    }
  }

  private func message(_ title: String, _ detail: String, confirmed: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(title, systemImage: confirmed ? "checkmark.circle.fill" : "info.circle")
        .font(.headline).foregroundStyle(confirmed ? Color.green : Color.primary)
      Text(flow.name).lineLimit(4).truncationMode(.middle).privacySensitive()
      note(detail)
    }
  }

  @ViewBuilder private func result(_ state: OneDriveCopyPermit.Outcome) -> some View {
    switch state {
    case .created:
      message(
        L("Cópia criada e conferida"),
        L("O OneDrive confirmou a criação e a releitura encontrou o mesmo conteúdo."),
        confirmed: true)
    case .matchingWithoutReceipt:
      message(
        L("Conteúdo igual, sem comprovante"),
        L(
          "A cópia atual corresponde ao arquivo selecionado. Não foi possível confirmar quem a criou."
        ))
    case .uncertain:
      message(
        L("Envio sem confirmação"),
        L(
          "Guarde o original. Você pode autorizar uma nova leitura para comparar com o conteúdo preparado para este envio, mesmo que o arquivo do Mac tenha mudado. A conferência pode baixar o arquivo inteiro e não envia nada."
        ))
      note(
        L(
          "Ao fechar esta janela ou iniciar outra operação, o Mountly descarta o resumo desta tentativa."
        ))
    }
  }

  @ViewBuilder private func comparison(
    _ state: OneDriveCopyPermit.Comparison, attempted: Bool = false
  ) -> some View {
    switch state {
    case .matches:
      message(
        attempted ? L("Conteúdo igual ao da tentativa") : L("Conteúdo igual"),
        attempted
          ? L(
            "A cópia corresponde aos bytes preparados para o envio. Não foi possível confirmar quem a criou. O arquivo do Mac pode ter mudado."
          ) : L("O arquivo atual no OneDrive corresponde ao arquivo selecionado no Mac."),
        confirmed: !attempted
      )
    case .different:
      message(
        L("Conteúdo diferente"),
        attempted
          ? L(
            "A cópia atual difere do conteúdo preparado para o envio. Guarde o original e confira as duas versões."
          ) : L("O arquivo no OneDrive tem outro conteúdo. Nenhum arquivo foi enviado."))
    case .changed:
      message(L("A versão mudou"), L("O arquivo mudou durante a conferência. Confira novamente."))
    case .absent:
      message(
        L("Arquivo não encontrado"), L("Não há um arquivo com esse nome na pasta do aplicativo."))
    }
  }

  private var actions: some View {
    HStack(spacing: 9) {
      Button(L("Fechar")) { flow.window.performClose(nil) }.keyboardShortcut(.cancelAction)
      Spacer()
      switch flow.step {
      case .selection:
        if flow.selection == nil {
          Button(L("Escolher arquivo…")) { flow.choose() }.keyboardShortcut(.defaultAction)
        } else {
          Button(L("Autorizar e consultar pasta…")) { flow.authorize() }
            .disabled(!flow.canAuthorize).buttonStyle(.borderedProminent)
        }
      case .review:
        Button(L("Voltar")) { flow.goBack() }
        Button(L("Só conferir")) { flow.confirm(comparing: true) }
        Button(L("Enviar cópia")) { flow.confirm(comparing: false) }.buttonStyle(.borderedProminent)
      case .result(.uncertain):
        Button(L("Nova consulta ou envio")) { flow.goBack() }
        Button(L("Autorizar e conferir…")) { flow.checkAttempt() }.buttonStyle(.borderedProminent)
      case .result, .comparison, .checkedAttempt:
        Button(L("Nova consulta ou envio")) { flow.goBack() }
      }
    }
  }
}
