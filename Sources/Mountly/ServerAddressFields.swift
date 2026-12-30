import MountCore
import SwiftUI

extension Binding where Value == Account {
  func serverField<T>(_ key: WritableKeyPath<Profile, T> & Sendable) -> Binding<T> {
    Binding<T>(
      get: { wrappedValue.profile[keyPath: key] },
      set: { newValue in
        wrappedValue.editServer { profile in
          let host = profile.host
          let port = profile.port
          profile[keyPath: key] = newValue
          if profile.kind == .s3, host != profile.host || port != profile.port {
            profile.allowPlain = false
          }
        }
      })
  }

  func secretField(_ key: WritableKeyPath<Account, String> & Sendable) -> Binding<String> {
    let target = wrappedValue.profile
    return Binding<String>(
      get: {
        guard wrappedValue.profile.acceptsSecret(from: target) else { return "" }
        return wrappedValue[keyPath: key]
      },
      set: { value in
        guard wrappedValue.profile.acceptsSecret(from: target) else { return }
        wrappedValue[keyPath: key] = value
      })
  }
}

struct ServerAddressFields: View {
  @Binding var account: Account
  let chooseService: () -> Void
  #if DEBUG
    @Environment(\.connectionProbe) private var probe
  #endif

  var body: some View {
    let s3 = account.profile.kind == .s3
    if s3 {
      HStack(spacing: 8) {
        Button(L("Configurar serviço S3…"), action: chooseService)
          #if DEBUG
            .onAppear {
              probe?.present = chooseService
              probe?.region = $account.serverField(\.region)
              probe?.server = $account.serverField(\.host)
            }
          #endif
        Spacer(minLength: 0)
        Toggle(
          "AWS CLI",
          isOn: Binding(
            get: { account.profile.awsProfile != nil },
            set: { account.useAWSCLI($0) })
        )
        .help(L("Usar perfil da AWS CLI")).accessibilityLabel(L("Usar perfil da AWS CLI"))
      }
    }
    if account.profile.awsProfile == nil {
      HStack {
        TextField(
          s3 ? L("Endpoint (vazio para AWS)") : L("Servidor"), text: $account.serverField(\.host))
        TextField(L("Porta"), value: $account.serverField(\.port), format: .number.grouping(.never))
          .frame(width: 66)
      }
    }
    if s3 {
      if account.profile.awsProfile == nil && Profile.localHTTPHost(account.profile.host) {
        Toggle(L("Usar HTTP sem criptografia neste Mac"), isOn: $account.serverField(\.allowPlain))
          .foregroundStyle(.orange).controlSize(.small)
      }
      TextField(L("Região"), text: $account.serverField(\.region))
      TextField("Bucket", text: $account.profile.bucket)
    }
  }
}
