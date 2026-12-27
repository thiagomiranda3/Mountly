import MountCore
import SwiftUI
import UniformTypeIdentifiers

@main struct MountlyApp: App {
  @StateObject var manager: Manager
  init() {
    let model = Manager()
    _manager = StateObject(wrappedValue: model)
    #if DEBUG || MOUNTLY_BENCH
      if CommandLine.arguments.contains("--smoke-test") { Task { await smokeTest(model) } }
    #endif
  }
  var body: some Scene {
    MenuBarExtra {
      Panel(model: manager)
    } label: {
      Image(
        systemName: manager.issues.isEmpty
          ? "externaldrive.connected.to.line.below" : "externaldrive.badge.exclamationmark"
      )
      .accessibilityLabel("Mountly")
    }.menuBarExtraStyle(.window)
  }
}

struct Panel: View {
  @ObservedObject var model: Manager
  @State private var editing: Account?
  @State private var activity = false
  @State private var remount: Summary?
  var body: some View {
    Group {
      if let editing {
        Editor(model: model, account: editing) { self.editing = nil }
      } else if activity {
        transfers
      } else {
        home
      }
    }.frame(width: 368).fixedSize(horizontal: false, vertical: true)
      .onAppear { model.refreshPending() }
      .alert(
        "Ejetar para editar?",
        isPresented: Binding(get: { remount != nil }, set: { if !$0 { remount = nil } }),
        presenting: remount
      ) { p in
        Button("Cancelar", role: .cancel) {}
        Button("Ejetar e editar") {
          Task {
            await model.eject(p.id)
            if model.mounts[p.id] == nil { edit(p) }
          }
        }
      } message: { _ in
        Text("Feche os arquivos em uso. Depois de salvar, monte o volume novamente.")
      }
  }
  var home: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 9) {
        Image(systemName: "externaldrive.connected.to.line.below").font(.title2).foregroundStyle(
          .teal)
        Text("Mountly").font(.title3.bold())
        Spacer()
        icon("square.and.arrow.down", "Importar modelo de conexão", loadTemplate)
        icon("arrow.up.arrow.down", "Transferências") { activity = true }
        icon("gearshape", "Ajustes…") { model.preferences() }
      }.padding(16)
      Divider()
      if model.profiles.isEmpty {
        VStack(spacing: 9) {
          Image(systemName: "externaldrive.badge.plus").font(.system(size: 36, weight: .light))
            .foregroundStyle(.secondary)
          Text("Seu primeiro volume").font(.headline)
          Text("Conecte um servidor ou bucket para abrir seus arquivos no Finder.").font(.callout)
            .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(24)
      } else {
        ScrollView {
          VStack(spacing: 2) {
            ForEach(model.profiles) { p in row(p) }
          }.padding(8)
        }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 380).fixedSize(
          horizontal: false, vertical: true)
      }
      VStack(spacing: 10) {
        Button {
          editing = Account(Profile())
        } label: {
          Label("Adicionar conexão", systemImage: "plus").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        if model.profiles.isEmpty {
          Button("Experimentar um volume de demonstração") {
            var p = Profile()
            p.name = "Mountly Demo"
            p.kind = .demo
            do {
              try model.save(Account(p))
              model.mount(Summary(p))
            } catch { model.alert = error.localizedDescription }
          }.buttonStyle(.link).font(.callout)
        }
        if let msg = model.alert {
          HStack {
            Text(msg).font(.caption)
            Spacer()
            icon("xmark", "Dispensar") { model.alert = nil }
          }
        }
      }.padding(.horizontal, 14).padding(.bottom, 14)
      Divider()
      HStack {
        Text(
          model.mounts.isEmpty
            ? "Nenhum volume montado"
            : model.mounts.count == 1
              ? "1 volume montado" : "\(model.mounts.count) volumes montados"
        )
        .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Sair") { model.quit() }.buttonStyle(.plain).disabled(model.busy)
      }.padding(.horizontal, 16).padding(.vertical, 11)
    }
  }
  func loadTemplate() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.message = "Revise o servidor antes de inserir suas credenciais."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let file = try FileHandle(forReadingFrom: url)
      defer { try? file.close() }
      editing = try ConnectionTemplate.read(file.read(upToCount: 65537) ?? Data())
    } catch { model.alert = error.localizedDescription }
  }
  func edit(_ p: Summary) {
    do { editing = try model.account(for: p) } catch { model.alert = error.localizedDescription }
  }
  func row(_ p: Summary) -> some View {
    let id = p.id
    let mounted = model.mounts[id] != nil
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 10) {
        Button {
          if mounted { model.reveal(id) } else { model.mount(p) }
        } label: {
          HStack(spacing: 10) {
            Image(systemName: mounted ? "externaldrive.fill" : "externaldrive").font(.title2)
              .foregroundStyle(mounted ? Color.teal : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
              Text(p.name).lineLimit(1).font(.headline)
              Text(
                p.kind.rawValue + " · "
                  + (model.working[id] ?? model.transfers[id]
                    ?? (mounted ? "Montado" : "Desmontado"))
              ).font(.caption).foregroundStyle(.secondary)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).help(mounted ? "Abrir no Finder" : "Montar")
        if p.readOnly {
          Image(systemName: "lock").font(.caption).foregroundStyle(.secondary).help(
            "Somente leitura")
        }
        icon("pencil", "Editar " + p.name) { if mounted { remount = p } else { edit(p) } }
        if mounted {
          icon("eject", "Ejetar " + p.name) { Task { await model.eject(id) } }
        } else {
          Button("Montar") { model.mount(p) }.controlSize(.small)
        }
      }.disabled(model.working[id] != nil)
      if let message = model.issues[id] { Text(message).font(.caption).foregroundStyle(.orange) }
      if let pending = model.pending[id], pending > 0 {
        Button("Ver pendências (\(pending))") { activity = true }.buttonStyle(.link).font(.caption)
      }
    }.padding(8)
  }
  var transfers: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          icon("chevron.backward", "Voltar") { activity = false }
          Text("Transferências").font(.headline)
        }
        Divider()
        if let message = model.alert {
          HStack {
            Text(message).font(.caption).foregroundStyle(.orange)
            Spacer()
            icon("xmark", "Dispensar") { model.alert = nil }
          }
        }
        if !model.bridges.isEmpty {
          if model.profiles.contains(where: { $0.kind == .s3 && model.mounts[$0.id] != nil }) {
            Menu("Copiar link S3 por 15 minutos…") {
              ForEach(model.profiles) { p in
                if p.kind == .s3 && model.mounts[p.id] != nil {
                  Button(p.name) { model.presign(p) }.disabled(model.working[p.id] != nil)
                }
              }
            }
          }
          Menu("Salvar cópia offline…") {
            ForEach(model.profiles) { p in
              if model.bridges[p.id] != nil {
                Button(p.name) { model.copyOffline(p.id) }.disabled(
                  model.working[p.id] != nil || model.copies[p.id] != nil)
              }
            }
          }
        }
        ForEach(model.profiles) { p in
          if let job = model.copies[p.id] { CopyProgress(model: model, job: job) }
        }
        if model.transfers.isEmpty && model.copies.isEmpty {
          Text("Nenhuma transferência em andamento.").foregroundStyle(.secondary)
        }
        ForEach(model.profiles) { p in
          if let status = model.transfers[p.id] { Text(p.name + " · " + status) }
          if let n = model.pending[p.id], n > 0, model.transfers[p.id] == nil {
            Text(p.name).font(.headline)
            ForEach(Journal.pending(p.id), id: \.self) { folder in
              if let record = try? PendingUpload(folder: folder) {
                HStack {
                  VStack(alignment: .leading) {
                    Text(record.path).lineLimit(1).truncationMode(.middle)
                    Text(record.description).font(.caption).foregroundStyle(.secondary)
                  }
                  Spacer()
                  Menu("Ações") {
                    Button("Salvar cópia") { model.export(record) }
                    if record.canRecover && !p.readOnly && model.bridges[p.id] != nil {
                      Button("Enviar com novo nome…") { model.recover(record, id: p.id) }
                    }
                    Button("Mover para o Lixo…") { model.discard(record, id: p.id) }
                  }.fixedSize().disabled(model.working[p.id] != nil)
                }
              }
            }
            Button("Abrir pasta de recuperação") { model.pendingFolder(p.id) }
          }
        }
        if !model.history.isEmpty {
          Divider()
          HStack {
            Text("Nesta sessão").font(.headline)
            Spacer()
            Button("Limpar") { model.history = [] }.buttonStyle(.link)
          }
          ForEach(model.history) { item in
            HStack {
              Text(item.text).lineLimit(1).truncationMode(.middle)
              Spacer()
              Text(item.time, style: .time).foregroundStyle(.secondary)
            }.font(.callout)
          }
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
    }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 440).fixedSize(
      horizontal: false, vertical: true)
  }
}
@MainActor func icon(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View
{
  Button(action: action) {
    Image(systemName: symbol).frame(width: 24, height: 24).contentShape(Rectangle())
  }
  .buttonStyle(.plain).help(label).accessibilityLabel(label)
}

struct Editor: View {
  @ObservedObject var model: Manager
  @State var account: Account
  let close: () -> Void
  @State private var testing = false
  @State private var confirm = false
  @State private var advanced = false
  @State private var status: String?
  @State private var success = false
  var body: some View {
    let editing = model.profiles.contains(where: { $0.id == account.profile.id })
    let kind = account.profile.kind
    VStack(spacing: 12) {
      HStack {
        icon("chevron.backward", "Voltar", close)
        Text(editing ? "Editar conexão" : "Nova conexão").font(.headline)
        Spacer()
        icon("square.and.arrow.up", "Exportar modelo de conexão", saveTemplate).disabled(testing)
        if editing { icon("trash", "Remover conexão") { confirm = true } }
      }
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          TextField("Nome no Finder", text: $account.profile.name)
          Picker("Protocolo", selection: $account.profile.kind) {
            ForEach(Provider.allCases) { Text($0.rawValue).tag($0) }
          }.disabled(editing).onChange(of: kind) { _, new in
            let id = account.profile.id
            let name = account.profile.name
            account = Account(Profile())
            account.profile.id = id
            account.profile.name = name
            account.profile.kind = new
            account.profile.port = new.port
            status = nil
          }
          if kind.native {
            TextField("Servidor", text: $account.profile.host)
            TextField("Porta", value: $account.profile.port, format: .number.grouping(.never))
            TextField(
              kind == .smb ? "Compartilhamento" : "Caminho exportado", text: $account.profile.root)
            Toggle("Somente leitura", isOn: $account.profile.readOnly)
            Text(
              "O macOS cuida da autenticação, da montagem e do nome no Finder. Alterações são enviadas diretamente ao servidor."
            ).font(.caption).foregroundStyle(.secondary)
          } else if kind.cloud {
            TextField("Nome do remoto no rclone", text: $account.profile.host)
            TextField("Pasta remota (opcional)", text: $account.profile.root)
            Text("Requer rclone configurado no Mac. Acesso somente para leitura, sob demanda.")
              .font(.caption).foregroundStyle(.secondary)
          } else if kind != .demo {
            HStack {
              TextField(
                kind == .s3 ? "Endpoint (vazio para AWS)" : "Servidor", text: $account.profile.host)
              TextField("Porta", value: $account.profile.port, format: .number.grouping(.never))
                .frame(width: 66)
            }
            if kind == .s3 {
              TextField("Região", text: $account.profile.region)
              TextField("Bucket", text: $account.profile.bucket)
            }
            TextField(
              kind == .s3 ? "Prefixo (opcional)" : "Pasta remota (opcional)",
              text: $account.profile.root)
            TextField(kind == .s3 ? "Access key ID" : "Usuário", text: $account.profile.user)
            SecureField(
              kind == .s3 ? "Secret access key" : "Senha ou frase da chave", text: $account.secret)
            if kind == .s3 { SecureField("Token de sessão (opcional)", text: $account.token) }
            if kind == .sftp {
              TextField("Caminho da chave privada (opcional)", text: $account.profile.key)
              TextField("known_hosts (padrão ~/.ssh/known_hosts)", text: $account.profile.known)
            }
            if kind == .ftp {
              Toggle(
                "Aceito enviar dados e senha sem criptografia", isOn: $account.profile.allowPlain
              ).foregroundStyle(.orange)
            }
            if kind.writable {
              Toggle("Somente leitura", isOn: $account.profile.readOnly)
              if !account.profile.readOnly {
                Text(
                  kind.usesRename
                    ? "Escrita experimental. Ao substituir, o Mountly guarda o original não vazio como Mountly-backup no servidor. Evite edições simultâneas."
                    : "Escrita experimental. Use uma pasta de teste. Substituições e edição simultânea têm restrições."
                ).font(.caption).foregroundStyle(.orange)
              }
            }
            DisclosureGroup("Limites desta conexão", isExpanded: $advanced) {
              VStack {
                limit("Cache de pastas (s)", $account.profile.ttl)
                limit("Transferência (KiB/s)", $account.profile.bandwidth)
                Text("Zero usa os ajustes gerais.").font(.caption).foregroundStyle(.secondary)
              }
            }
          }
          Toggle("Montar ao abrir o Mountly", isOn: $account.profile.auto)
        }.textFieldStyle(.roundedBorder).disabled(testing)
      }.frame(maxHeight: 460).scrollBounceBehavior(.basedOnSize).fixedSize(
        horizontal: false, vertical: true)
      if let status { Text(status).foregroundStyle(success ? Color.green : .orange).font(.callout) }
      HStack {
        Button(testing ? "Testando…" : (kind.native ? "Validar endereço" : "Testar conexão")) {
          test()
        }
        Spacer()
        Button("Cancelar", action: close).keyboardShortcut(.cancelAction)
        Button("Salvar") {
          do {
            try model.save(account)
            close()
          } catch {
            success = false
            status = error.localizedDescription
          }
        }.keyboardShortcut(.defaultAction)
      }.disabled(testing)
    }.padding(16)
      .onChange(of: account.profile) { old, new in
        status = nil
        if old.endpoint != new.endpoint || old.port != new.port {
          account.secret = ""
          account.token = ""
          account.profile.key = ""
          if new.kind == .s3 { account.profile.user = "" }
        }
      }.onChange(of: account.secret) { status = nil }.onChange(of: account.token) { status = nil }
      .confirmationDialog(
        "Remover este perfil e suas credenciais?", isPresented: $confirm
      ) {
        Button("Remover perfil", role: .destructive) {
          do {
            try model.remove(account.profile.id)
            close()
          } catch {
            success = false
            status = error.localizedDescription
          }
        }
      }
  }
  func saveTemplate() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Mountly.json"
    panel.message =
      "Inclui nome, servidor, porta, pasta, bucket, região e limites. Credenciais e chaves ficam de fora."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let data = try ConnectionTemplate(account.profile).encoded()
      _ = try ConnectionTemplate.read(data)
      try data.write(to: url, options: .atomic)
      success = true
      status = "Modelo exportado."
    } catch {
      success = false
      status = error.localizedDescription
    }
  }
  func limit(_ name: String, _ value: Binding<Int>) -> some View {
    HStack {
      Text(name)
      Spacer()
      TextField("0", value: value, format: .number.grouping(.never)).frame(width: 75)
    }
  }
  func test() {
    testing = true
    status = nil
    Task {
      defer { testing = false }
      do {
        if account.profile.kind.native {
          _ = try account.profile.shareURL()
          success = true
          status = "Endereço válido. Monte o volume para testar a conexão."
          return
        }
        _ = try await Storage(account).list("")
        success = true
        status = "Conexão verificada."
      } catch {
        success = false
        status = error.localizedDescription
      }
    }
  }
}
