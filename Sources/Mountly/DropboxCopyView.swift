import MountCore
import SwiftUI

struct DropboxCopyView: View {
  @ObservedObject var flow: DropboxCopyWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(systemName: flow.comparing ? "doc.text.magnifyingglass" : "arrow.up.doc")
          .font(.title).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 4) {
          Text(flow.title).font(.headline)
          Text(flow.address.isEmpty ? flow.connection.name : flow.address).foregroundStyle(
            .secondary
          )
          .fixedSize(horizontal: false, vertical: true).privacySensitive()
        }
      }
      Divider()
      if let file = flow.selection {
        HStack(spacing: 10) {
          Text(file.name).lineLimit(3).truncationMode(.middle).privacySensitive()
          Spacer()
          Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
            .foregroundStyle(.secondary)
          if case .selection = flow.step {
            Button(L("Trocar…")) { flow.choose() }.disabled(flow.working)
          }
        }
      }
      Group {
        switch flow.step {
        case .selection: selection
        case .browser: browser
        case .review: review
        case .result(let outcome): result(outcome)
        case .comparison(let state): comparison(state)
        }
      }.disabled(flow.working)
      if !flow.issue.isEmpty {
        Text(flow.issue).font(.callout).foregroundStyle(.red).fixedSize(
          horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      HStack {
        if flow.working {
          ProgressView().controlSize(.small)
          Text(flow.activity).font(.callout)
          Spacer()
          Button(L("Cancelar")) { flow.stop() }.disabled(flow.stopping)
        } else {
          Button(L("Fechar")) { flow.window.performClose(nil) }.keyboardShortcut(.cancelAction)
          Spacer()
          actions
        }
      }
    }.padding(20).frame(
      minWidth: 450, idealWidth: 456, maxWidth: .infinity, minHeight: 372, alignment: .topLeading)
  }

  private func explanation(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(
      horizontal: false, vertical: true)
  }

  private var selection: some View {
    VStack(alignment: .leading, spacing: 10) {
      if flow.selection != nil {
        TextField(L("Nome na raiz do Dropbox"), text: $flow.name).privacySensitive()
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
        Label(L("Um arquivo local de até 150 MiB"), systemImage: "doc")
        explanation(
          L(
            "A cópia vai para a raiz desta conta. Se o nome já existir, o envio será recusado. O disco no Finder continua em leitura."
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
      Text(L("Destino na raiz do Dropbox")).font(.callout).foregroundStyle(.secondary)
      Text("/" + flow.name).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled).privacySensitive()
    }
  }

  private var review: some View {
    VStack(alignment: .leading, spacing: 12) {
      destination
      explanation(
        L(
          "Confira o nome completo e a conta acima. O Mountly cria um arquivo novo e baixa a versão enviada para conferir os bytes."
        ))
      explanation(L("Se outro cliente criar esse nome primeiro, a cópia dele será preservada."))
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
          "Há uma cópia com os mesmos bytes no Dropbox. A resposta do envio não chegou completa. Guarde o original e confira o destino."
        ))
    case .uncertain:
      Label(L("Envio sem confirmação"), systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
      explanation(
        L(
          "O arquivo pode ter chegado ao Dropbox. O Mountly não repetiu o envio. Preserve o original e confira o destino antes de tentar novamente."
        ))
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
      Button(L("Enviar cópia")) { flow.send() }.buttonStyle(.borderedProminent)
    case .result(.created): EmptyView()
    case .result:
      Button(L("Conferir destino")) { flow.compare() }
    case .comparison:
      Button(L("Nova seleção")) { flow.startOver() }
      Button(L("Conferir de novo")) { flow.compare() }
    }
  }
}
