import MountCore
import SwiftUI

struct ServerAddressFields: View {
  @Binding var account: Account
  let chooseService: () -> Void
  #if DEBUG
    @Environment(\.connectionProbe) private var probe
  #endif

  private func field<T>(_ key: WritableKeyPath<Profile, T>) -> Binding<T> {
    Binding(
      get: { account.profile[keyPath: key] },
      set: { newValue in account.editServer { $0[keyPath: key] = newValue } })
  }

  var body: some View {
    let s3 = account.profile.kind == .s3
    if s3 {
      HStack(spacing: 8) {
        Button(L("Configurar serviço S3…"), action: chooseService)
          #if DEBUG
            .onAppear {
              probe?.present = chooseService
              probe?.region = field(\.region)
              probe?.server = field(\.host)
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
        TextField(s3 ? L("Endpoint (vazio para AWS)") : L("Servidor"), text: field(\.host))
        TextField(L("Porta"), value: field(\.port), format: .number.grouping(.never)).frame(
          width: 66)
      }
    }
    if s3 {
      TextField(L("Região"), text: field(\.region))
      TextField("Bucket", text: $account.profile.bucket)
    }
  }
}
