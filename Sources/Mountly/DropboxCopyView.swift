import MountCore
import SwiftUI

struct DropboxCopyView: View {
  @ObservedObject var flow: DropboxCopyWindow

  private var changeFile: (() -> Void)? {
    guard case .selection = flow.step else { return nil }
    return { flow.choose() }
  }

  var body: some View {
    CloudCopyPanel(flow: flow, title: flow.title, changeFile: changeFile) {
      switch flow.step {
      case .selection: selection
      case .browser: browser
      case .review(let permit): review(permit)
      case .result(let outcome): result(outcome)
      case .comparison(let state): comparison(state)
      }
    } actions: {
      HStack {
        Button(L("Fechar")) { flow.window.performClose(nil) }.keyboardShortcut(.cancelAction)
        Spacer()
        actions
      }
    }
  }

  private func explanation(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
      horizontal: false, vertical: true)
  }

  private var selection: some View {
    VStack(alignment: .leading, spacing: 10) {
      if flow.selection != nil {
        if !flow.folderPath.isEmpty {
          Label(flow.folderPath, systemImage: "folder").lineLimit(2).truncationMode(.middle)
            .help(flow.folderPath).privacySensitive()
        }
        TextField(L("Nome no Dropbox"), text: $flow.name).privacySensitive()
        if !DropboxCopyPermit.validName(flow.name) {
          explanation(L("Escolha um nome de arquivo visível, sem barras nem espaços nas pontas."))
        }
        explanation(
          L(
            "Escolha Apenas conferir para comparar a versão atual em modo de leitura. Isso pode baixar o arquivo inteiro."
          ))
        explanation(
          L(
            "Se enviar, apenas o conteúdo será copiado. Etiquetas e outros atributos do Mac ficam no original."
          ))
      } else {
        CloudCopyDropZone(flow: flow)
        explanation(
          L(
            "O destino é a pasta montada. Se o nome já existir, a cópia será recusada. O disco no Finder continua em leitura."
          ))
      }
      explanation(
        L(
          "Só o envio pede permissão de escrita no navegador. O Mountly usa esse acesso uma vez e não o salva."
        ))
      if flow.selection == nil {
        explanation(L("Para enviar, habilite files.content.write na App key da conexão."))
      }
    }
  }

  private var browser: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(L("Autorize no navegador")).font(.headline)
      explanation(
        L("Confira a conta no Dropbox. Cole o código abaixo e revise o destino antes de enviar."))
      SecureField(L("Código do Dropbox"), text: $flow.code).privacySensitive()
      explanation(L("O código é usado uma vez. Feche esta janela se não quiser enviar o arquivo."))
    }
  }

  private var destination: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(L("Destino no Dropbox")).font(.callout).foregroundStyle(.secondary)
      ViewThatFits(in: .vertical) {
        fullPath
        ScrollView { fullPath.frame(maxWidth: .infinity, alignment: .leading) }
          .frame(height: 78)
      }.frame(maxHeight: 78, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var fullPath: some View {
    Text(verbatim: flow.fullPath).font(.body.weight(.medium))
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled).privacySensitive()
  }

  private func review(_ permit: DropboxCopyPermit) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      destination
      if let id = permit.folderID {
        Text(verbatim: id).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
          .textSelection(.enabled).privacySensitive()
          .accessibilityLabel(L("ID da pasta")).accessibilityValue(id)
        explanation(
          L(
            "Se a pasta for movida durante o envio, a cópia pode acompanhá-la e ficar visível a quem tiver acesso no novo local."
          ))
        if permit.shared {
          Toggle(L("Confirmo o envio para esta pasta compartilhada."), isOn: $flow.sharedConfirmed)
            .toggleStyle(.checkbox)
        }
      }
      explanation(
        L(
          "Confira o nome completo e a conta acima. O Mountly cria um arquivo novo e baixa a versão enviada para conferir os bytes."
        ))
      explanation(L("Se outro cliente criar esse nome primeiro, a cópia dele será preservada."))
      explanation(
        L(
          "Se faltar a confirmação do envio, o Mac guarda uma referência para conferir a tentativa mais tarde."
        ))
    }
  }

  @ViewBuilder private func result(_ state: DropboxCopyPermit.Outcome) -> some View {
    destination
    switch state {
    case .created:
      Label(L("Cópia criada e conferida"), systemImage: "checkmark.circle.fill").foregroundStyle(
        .green)
      explanation(
        L(
          "Se o novo arquivo ainda não aparecer no disco, atualize a pasta. O original foi preservado."
        ))
    case .matchingWithoutReceipt:
      Label(
        L("Conteúdo igual, envio sem confirmação"), systemImage: "exclamationmark.triangle.fill"
      ).foregroundStyle(.orange)
      explanation(
        L(
          "Há uma cópia com os mesmos bytes no Dropbox. Não foi possível confirmar se este Mac a criou. Guarde o original e confira o destino."
        ))
    case .uncertain:
      Label(L("Envio sem confirmação"), systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      explanation(
        L(
          "O arquivo pode ter chegado ao Dropbox. O Mountly não repetiu o envio. Preserve o original e confira o destino antes de tentar novamente."
        ))
      explanation(flow.previousAttemptsHint)
    }
  }

  @ViewBuilder private func comparison(_ state: DropboxCopyReview.Result?) -> some View {
    destination
    switch state {
    case .matches:
      Label(L("O conteúdo confere"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
      explanation(
        L(
          "Os bytes no Dropbox correspondem à seleção original. A conferência não identifica quem criou o arquivo."
        ))
    case .differs:
      Label(L("O conteúdo é diferente"), systemImage: "doc.on.doc").foregroundStyle(.orange)
      explanation(
        L(
          "O arquivo no Dropbox tem outro tamanho ou conteúdo. Guarde as duas versões para comparar."
        ))
    case .missing:
      Label(L("Nome não encontrado"), systemImage: "doc.badge.ellipsis").foregroundStyle(.orange)
      explanation(
        L(
          "O Dropbox não encontrou esse nome agora. A resposta pode mudar. Guarde o original e confira de novo antes de enviar."
        ))
    case nil:
      if !flow.working { Label(L("Conferência incompleta"), systemImage: "exclamationmark.circle") }
    }
    explanation(L("Nenhum arquivo foi enviado nesta conferência."))
  }

  @ViewBuilder private var actions: some View {
    switch flow.step {
    case .selection:
      if flow.selection == nil {
        Button(L("Escolher arquivo…")) { flow.choose() }.keyboardShortcut(.defaultAction)
      } else {
        Button(L("Apenas conferir")) { flow.compare() }
          .disabled(!DropboxCopyPermit.validName(flow.name))
        Button(L("Autorizar no navegador…")) { flow.authorize() }
          .disabled(!DropboxCopyPermit.validName(flow.name))
      }
    case .browser:
      Button(L("Voltar")) { flow.startOver() }
      Button(L("Conferir conta")) { flow.confirmAccount() }.keyboardShortcut(.defaultAction)
        .disabled(flow.code.isEmpty)
    case .review:
      Button(L("Voltar")) { flow.startOver() }
      Button(L("Enviar cópia")) { flow.send() }.buttonStyle(.borderedProminent).disabled(
        !flow.canSend)
    case .result(.created): EmptyView()
    case .result:
      Button(L("Conferir destino")) { flow.compare() }
    case .comparison:
      Button(L("Nova seleção")) { flow.startOver() }
      Button(L("Conferir de novo")) { flow.compare() }
    }
  }
}
