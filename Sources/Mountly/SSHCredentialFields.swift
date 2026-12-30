import MountCore
import SwiftUI

struct SSHCredentialFields: View {
  @Binding var account: Account
  @State private var expanded = false

  #if DEBUG
    @Environment(\.connectionProbe) private var probe
  #endif

  private var file: String {
    let path = account.profile.knownFile
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.utf8.starts(with: (home + "/").utf8) ? "~" + path.dropFirst(home.count) : path
  }

  private var server: String {
    let p = account.profile
    return p.port == 22 ? p.host : "[\(p.host)]:\(p.port)"
  }

  var body: some View {
    pathField(L("Arquivo known_hosts"), $account.serverField(\.known), hint: "~/.ssh/known_hosts")
    DisclosureGroup(isExpanded: $expanded) {
      VStack(alignment: .leading, spacing: 6) {
        Text(verbatim: file).font(.system(.caption, design: .monospaced))
          .textSelection(.enabled).privacySensitive()
        if !account.profile.host.isEmpty {
          Text(verbatim: server).font(.system(.caption, design: .monospaced)).privacySensitive()
        }
        Text(
          L(
            "Peça a impressão digital SHA-256 ao administrador por um canal independente. Compare com a exibida em Testar conexão."
          ))
        Text(
          L(
            "Chave desconhecida indica que não há uma entrada reconhecida para esse servidor. Se a chave mudou, interrompa o acesso e confirme a troca."
          ))
        Text(L("O Mountly só lê o known_hosts. Use um arquivo com a identidade verificada."))
      }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    } label: {
      Label(L("Como conferir a identidade SSH"), systemImage: "key")
        .font(.callout)
    }
    .transaction(value: expanded) {
      $0.animation = nil
      $0.disablesAnimations = true
    }
    TextField(L("Usuário"), text: $account.serverField(\.user))
    pathField(L("Caminho da chave privada (opcional)"), $account.serverField(\.key))
    SecureField(
      account.profile.key.isEmpty ? L("Senha") : L("Frase da chave privada (opcional)"),
      text: $account.secretField(\.secret)
    )
    #if DEBUG
      .onAppear {
        probe?.sshHelp = $expanded
        probe?.privateKey = $account.serverField(\.key)
        probe?.knownHosts = $account.serverField(\.known)
        probe?.sshSecret = $account.secretField(\.secret)
      }
    #endif
    .id(account.profile.key.isEmpty)
  }

  private func pathField(_ label: String, _ path: Binding<String>, hint: String? = nil) -> some View
  {
    HStack {
      TextField(label, text: path, prompt: Text(verbatim: hint ?? label)).privacySensitive().help(
        label)
      icon("folder", label) {
        let picker = NSOpenPanel()
        picker.message = label
        picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser
          .appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url { path.wrappedValue = url.path }
      }
    }
  }
}
