import MountCore
import SwiftUI

struct DropboxCopyView: View {
  @ObservedObject var flow: DropboxCopyWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(systemName: "arrow.up.doc").font(.title).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 4) {
          Text(L("Enviar cópia ao Dropbox")).font(.headline)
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
            "Só o conteúdo do arquivo será enviado. Etiquetas e outros atributos do Mac ficam no original."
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
          "O Dropbox pedirá permissão para gravar. O Mountly usa o acesso temporário só para criar esta cópia e não o salva."
        ))
      if flow.selection == nil {
        explanation(L("A App key da conexão precisa permitir files.content.write."))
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

  @ViewBuilder private var actions: some View {
    switch flow.step {
    case .selection:
      if flow.selection == nil {
        Button(L("Escolher arquivo…")) { flow.choose() }.keyboardShortcut(.defaultAction)
      } else {
        Button(L("Autorizar no navegador…")) { flow.authorize() }.keyboardShortcut(.defaultAction)
          .disabled(!DropboxCopyPermit.validName(flow.name))
      }
    case .browser:
      Button(L("Voltar")) { flow.startOver() }
      Button(L("Conferir conta")) { flow.confirmAccount() }.keyboardShortcut(.defaultAction)
        .disabled(flow.code.isEmpty)
    case .review:
      Button(L("Voltar")) { flow.startOver() }
      Button(L("Enviar cópia")) { flow.send() }.buttonStyle(.borderedProminent)
    case .result: EmptyView()
    }
  }
}
