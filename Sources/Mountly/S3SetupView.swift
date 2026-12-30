import MountCore
import SwiftUI

struct S3SetupView: View {
  let profile: Profile
  @State var draft: S3Setup
  let cancel: () -> Void
  let apply: (S3Setup.Endpoint) -> Void
  #if DEBUG
    @Environment(\.connectionProbe) private var probe
  #endif

  private var service: Binding<S3Setup.Service> {
    Binding(
      get: { draft.service },
      set: { value in
        guard value != draft.service else { return }
        draft = S3Setup(selecting: value, for: profile)
      })
  }

  @ViewBuilder private var inputs: some View {
    if profile.awsProfile == nil {
      Picker(L("Serviço"), selection: service) {
        ForEach(S3Setup.Service.allCases, id: \.self) { service in
          Text(verbatim: service == .minio ? L("MinIO ou S3 compatível") : service.rawValue).tag(
            service)
        }
      }
    } else {
      Text(verbatim: "Amazon S3 · AWS CLI").fontWeight(.medium)
    }
    if draft.service == .r2 {
      TextField(L("ID da conta Cloudflare"), text: $draft.accountID).privacySensitive()
      Picker(L("Jurisdição"), selection: $draft.jurisdiction) {
        Text(L("Padrão")).tag(S3Setup.Jurisdiction.global)
        Text(L("União Europeia")).tag(S3Setup.Jurisdiction.eu)
        Text(verbatim: "FedRAMP").tag(S3Setup.Jurisdiction.fedramp)
      }
      Text(
        L("Copie o ID de 32 caracteres no painel da Cloudflare e confira a jurisdição do bucket.")
      )
      .font(.caption).foregroundStyle(.secondary)
    } else {
      if draft.service == .minio {
        HStack(alignment: .bottom) {
          VStack(alignment: .leading, spacing: 4) {
            Text(L("Servidor da API S3")).font(.caption)
            TextField(L("Servidor da API S3"), text: $draft.server).labelsHidden()
              .privacySensitive()
          }
          VStack(alignment: .leading, spacing: 4) {
            Text(L("Porta da API")).font(.caption)
            TextField(L("Porta da API"), text: $draft.port).labelsHidden()
          }.frame(width: 94)
        }
        Text(
          L(
            "Use o endereço da API, sem protocolo ou caminho. O painel do MinIO pode usar outra porta."
          )
        )
        .font(.caption).foregroundStyle(.secondary)
        if draft.offersLocalHTTP {
          Toggle(L("Usar HTTP sem criptografia neste Mac"), isOn: $draft.localHTTP)
            .foregroundStyle(.orange).controlSize(.small)
        }
      }
      HStack {
        Text(L("Região"))
        TextField(L("Região"), text: $draft.region)
        if draft.service != .minio {
          Menu(L("Sugestões")) {
          ForEach(draft.service.regions, id: \.self) { region in
            Button(region == "sa-east-1" ? "sa-east-1 · São Paulo" : region) {
              draft.region = region
            }
          }
          }.fixedSize()
        }
      }
      if draft.service != .minio {
        Text(
          L(
            "Consulte a região do bucket no painel do serviço. Se faltar na lista, digite o código."
          )
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private var preview: some View {
    if let endpoint = draft.endpoint {
      VStack(alignment: .leading, spacing: 6) {
        Label(
          (endpoint.allowPlain ? "HTTP · " : "HTTPS · ") + String(endpoint.port),
          systemImage: endpoint.allowPlain ? "lock.open" : "lock"
        ).font(.caption.weight(.medium))
        Text(verbatim: endpoint.server)
          .font(.system(.body, design: .monospaced)).privacySensitive().textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
        Text(L("Região") + " · " + endpoint.region).font(.callout)
        if !profile.bucket.isEmpty {
          Text(verbatim: "Bucket · " + profile.bucket).privacySensitive()
        }
        if !profile.root.isEmpty {
          Text(verbatim: L("Prefixo") + " · " + profile.root).privacySensitive()
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
      if endpoint.changes(profile) {
        Text(
          L(
            "Trocar o servidor, a porta, o protocolo ou a região limpa as credenciais do formulário, ativa somente leitura e desliga a montagem automática."
          )
        )
        .font(.caption)
      }
    } else {
      Group {
        switch draft.service {
        case .r2: Text(L("Confira o ID da conta Cloudflare."))
        case .minio: Text(L("Confira o servidor, a porta da API e a região."))
        default: Text(L("Confira o código da região."))
        }
      }.foregroundStyle(.orange).font(.callout)
    }
    Text(L("Aplique para revisar o formulário. A conexão só muda depois de salvar."))
      .font(.caption).foregroundStyle(.secondary)
  }

  private func confirm() {
    if let endpoint = draft.endpoint { apply(endpoint) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(L("Configurar serviço S3")).font(.headline)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          inputs
          preview
        }.textFieldStyle(.roundedBorder).frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true).padding(.vertical, 2)
      }
      .frame(maxHeight: min(460, max(180, (NSScreen.main?.visibleFrame.height ?? 680) - 220)))
      .scrollBounceBehavior(.basedOnSize)
      .fixedSize(horizontal: false, vertical: true)
      Divider()
      HStack {
        Spacer()
        Button(L("Cancelar"), action: cancel).keyboardShortcut(.cancelAction)
        Button(L("Aplicar"), action: confirm).keyboardShortcut(.defaultAction).disabled(
          draft.endpoint == nil)
      }
    }.padding(16)
      #if DEBUG
        .onAppear {
          probe?.preview(draft: $draft, service: service, apply: confirm, cancel: cancel)
        }
      #endif
  }
}
