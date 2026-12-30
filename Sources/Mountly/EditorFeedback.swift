import MountCore
import SwiftUI

/// Publish a connection result as one value. A later error cannot inherit
/// the previous result's color or SSH fingerprint.
struct EditorFeedback: Equatable {
  let message: String
  let success: Bool
  let fingerprint: String?

  init(_ message: String, success: Bool, fingerprint: String? = nil) {
    self.message = message
    self.success = success
    self.fingerprint = fingerprint
  }

  init(_ error: Error, testing kind: Provider? = nil) {
    var description = error.localizedDescription
    if kind == .s3, let failure = error as? Failure, [301, 307, 400, 404].contains(failure.status) {
      description += " " + L("Confira o endpoint, a região e o nome do bucket.")
    }
    self.init(description, success: false, fingerprint: (error as? SSHHostIssue)?.fingerprint)
  }

  init(_ result: ConnectionResult, for kind: Provider) {
    switch result {
    case .nativeAddress:
      self.init(L("Endereço válido. Monte o volume para testar a conexão."), success: true)
    case .available:
      let message =
        switch kind {
        case .s3: L("Consulta de leitura aceita pelo S3.")
        case .dav:
          L("Pasta WebDAV confirmada. Use “Explorar sem montar” para ver o conteúdo.")
        default: L("Conexão verificada.")
        }
      self.init(message, success: true)
    case .emptyBucket:
      self.init(L("Acesso confirmado. O bucket não retornou itens."), success: true)
    case .emptyPrefix:
      self.init(
        L("Acesso confirmado. Nenhum item visível nessa pasta. Confira o prefixo antes de salvar."),
        success: false)
    case .verifiedSSH(let fingerprint):
      self.init(
        L("Chave SSH confirmada pelo known_hosts."), success: true, fingerprint: fingerprint)
    }
  }

  @MainActor var view: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(message).foregroundStyle(success ? Color.green : .orange).font(.callout)
        .fixedSize(horizontal: false, vertical: true)
      if let fingerprint {
        if !success {
          Text(L("Chave apresentada pelo servidor")).font(.caption).foregroundStyle(.secondary)
        }
        Text(verbatim: fingerprint)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled).privacySensitive()
          .lineLimit(1).minimumScaleFactor(0.8)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}
