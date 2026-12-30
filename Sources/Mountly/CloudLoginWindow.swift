import AppKit
import MountCore
import SwiftUI

/// Authentication must outlive a transient menu that loses focus when the
/// browser opens. The window owns exactly one draft until a normal editor save.
@MainActor final class CloudLoginWindow: NSObject, NSWindowDelegate, ObservableObject {
  typealias Sites = @Sendable (Account, SharePointSite) async throws -> SharePointCatalog
  typealias Login = @Sendable (Account, SharePointID?) async throws -> CloudApproval
  enum Phase {
    case introduction, waiting, stopping
    case enterCode(DropboxLogin)
    case revoking, revoked, revocationUnknown
    case failed(String)
    case libraries(SharePointCatalog)
    case review(CloudApproval)
    case editing
  }
  let window: NSWindow
  private weak var manager: Manager?
  private let login: Login
  private let sites: Sites
  #if DEBUG
    var previewBrowser: ((URL) -> Bool)?
    var previewExchange: (@Sendable (Account) async throws -> CloudApproval)?
  #endif
  private var didRestore: (() -> Void)?
  private var task: Task<Void, Never>?
  private var closed = false
  private var unsavedLogin = false
  var working: Bool { task != nil }
  private(set) var draft: Account
  @Published private(set) var phase: Phase = .introduction
  @Published var selectLibrary = false
  @Published var libraryText = ""
  @Published var selectedLibrary: UUID?
  @Published var libraryFilter = "" {
    didSet { if oldValue != libraryFilter { selectedLibrary = nil } }
  }
  @Published var appKeyText = ""
  @Published var code = ""
  var isDropbox: Bool { draft.profile.kind == .dropbox }
  private var appKey: String {
    draft.dropboxAppKey ?? appKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  var canRevoke: Bool {
    guard isDropbox, !unsavedLogin, draft.cloudAddress != nil, let manager,
      !manager.busy, manager.mounts[draft.profile.id] == nil,
      let revision = draft.profile.catalogRevision
    else { return false }
    return manager.profiles.contains { $0.id == draft.profile.id && $0.revision == revision }
  }
  var offersLibrary: Bool {
    draft.profile.kind == .onedrive && draft.cloudAddress == nil
      && draft.requiredCloudAddress == nil
  }
  var needsLibraryID: Bool { offersLibrary && selectLibrary }
  var site: SharePointSite? { needsLibraryID ? SharePointSite(libraryText) : nil }
  var canStart: Bool {
    if isDropbox { return DropboxLogin.acceptsAppKey(appKey) }
    return !needsLibraryID || SharePointID(libraryText) != nil || site != nil
  }
  var libraries: [SharePointCatalog.Choice] {
    guard case .libraries(let list) = phase, site == list.site else { return [] }
    let filter = libraryFilter.trimmingCharacters(in: .whitespacesAndNewlines)
    if filter.isEmpty { return list.choices }
    return list.choices.filter {
      $0.title.localizedStandardContains(filter) || $0.location.localizedStandardContains(filter)
    }
  }

  init(
    _ manager: Manager, account: Account, restoring: SettingsArchive.Connection? = nil,
    didRestore: (() -> Void)? = nil,
    sites: @escaping Sites = { try await CloudApproval.libraries(for: $0, at: $1) },
    login: @escaping Login = { try await CloudApproval.request(for: $0, library: $1) }
  ) {
    self.manager = manager
    draft = account
    self.login = login
    self.sites = sites
    self.didRestore = didRestore
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 414, height: 340),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
    )
    super.init()
    window.title = L("Conta na nuvem") + " · Mountly"
    window.delegate = self
    window.isReleasedWhenClosed = false
    window.hidesOnDeactivate = false
    let controller = NSHostingController(
      rootView: CloudLoginView(flow: self, model: manager, restoring: restoring))
    controller.sizingOptions = .minSize
    window.contentViewController = controller
    window.setContentSize(
      NSSize(width: 414, height: [.onedrive, .dropbox].contains(account.profile.kind) ? 452 : 340))
    window.center()
  }

  func present() {
    guard !closed else { return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    guard !closed else { return }
    closed = true
    if manager?.profiles.contains(where: { $0.id == draft.profile.id }) == true {
      didRestore?()
    }
    didRestore = nil
    clearCode()
    appKeyText = ""
    task?.cancel()
    window.contentViewController = nil
    phase = .introduction
    draft = Account(Profile())
    libraryText = ""
    clearSelection()
    releaseIfClosed()
  }

  private func releaseIfClosed() {
    guard closed, task == nil else { return }
    if manager?.cloudWindow === self { manager?.cloudWindow = nil }
  }

  func start() {
    guard !closed, task == nil, draft.maySignIn, canStart else { return }
    let library = needsLibraryID ? SharePointID(libraryText) : nil
    switch phase {
    case .introduction, .failed: break
    default: return
    }
    if isDropbox {
      do {
        let request = try DropboxLogin(for: draft, appKey: appKey)
        guard openBrowser(request.authorizationURL) else {
          request.cancel()
          throw Failure(L("Não foi possível abrir o navegador."))
        }
        phase = .enterCode(request)
      } catch { phase = .failed(error.localizedDescription) }
      return
    }
    if let site {
      clearSelection()
      waitForResult(Phase.libraries) { [draft, sites] in try await sites(draft, site) }
    } else {
      waitForLogin { [login, draft] in try await login(draft, library) }
    }
  }

  private func clearSelection() {
    selectedLibrary = nil
    libraryFilter = ""
  }

  func connectLibrary() {
    guard !closed, task == nil, draft.maySignIn, let selectedLibrary,
      let choice = libraries.first(where: { $0.id == selectedLibrary })
    else { return }
    clearSelection()
    waitForLogin { [login, draft] in
      try await login(draft, choice.drive).checking(choice)
    }
  }

  private func openBrowser(_ url: URL) -> Bool {
    #if DEBUG
      if let previewBrowser { return previewBrowser(url) }
    #endif
    return NSWorkspace.shared.open(url)
  }

  private func clearCode() {
    if case .enterCode(let authorization) = phase { authorization.cancel() }
    code = ""
  }

  func submit() {
    guard !closed, task == nil, case .enterCode(let authorization) = phase, !code.isEmpty else {
      return
    }
    let value = code
    code = ""
    #if DEBUG
      if let previewExchange {
        authorization.cancel()
        waitForLogin { [draft] in try await previewExchange(draft) }
        return
      }
    #endif
    waitForLogin { [draft] in try await authorization.finish(value, for: draft) }
  }

  private func waitForLogin(_ operation: @escaping @Sendable () async throws -> CloudApproval) {
    waitForResult(Phase.review, operation)
  }

  private func waitForResult<Value: Sendable>(
    _ show: @escaping (Value) -> Phase, _ operation: @escaping @Sendable () async throws -> Value
  ) {
    phase = .waiting
    task = Task {
      defer {
        self.task = nil
        self.releaseIfClosed()
      }
      do {
        try Task.checkCancellation()
        let result = try await operation()
        try Task.checkCancellation()
        guard !self.closed else { return }
        self.phase = show(result)
      } catch {
        guard !self.closed else { return }
        if Task.isCancelled {
          self.phase = .introduction
        } else {
          self.phase = .failed(error.localizedDescription)
        }
      }
    }
  }

  func revoke() {
    guard !closed, task == nil, case .introduction = phase, canRevoke else { return }
    phase = .revoking
    task = Task { [draft] in
      defer {
        self.task = nil
        self.releaseIfClosed()
      }
      do {
        try await draft.revokeDropbox()
        if !self.closed { self.phase = .revoked }
      } catch {
        if !self.closed { self.phase = .revocationUnknown }
      }
    }
  }

  func cancel() {
    guard !closed else { return }
    if case .revoking = phase { return }
    clearCode()
    clearSelection()
    if let task {
      phase = .stopping
      task.cancel()
    } else {
      phase = .introduction
    }
  }

  func confirm() {
    guard !closed, task == nil, case .review(let approval) = phase else { return }
    do {
      draft = try approval.confirming(draft)
      unsavedLogin = true
      appKeyText = ""
      libraryText = ""
      selectLibrary = false
      edit()
    } catch {
      phase = .failed(error.localizedDescription)
    }
  }

  func edit() {
    guard !closed, task == nil else { return }
    phase = .editing
    let room = max(320, (window.screen?.visibleFrame.height ?? 720) - 86)
    window.setContentSize(NSSize(width: max(414, window.frame.width), height: min(room, 510)))
  }

  func again(_ account: Account) {
    guard !closed, task == nil, account.profile.id == draft.profile.id, account.maySignIn else {
      return
    }
    draft = account
    clearSelection()
    appKeyText = ""
    libraryText = ""
    selectLibrary = false
    phase = .introduction
  }
}

extension Manager {
  @discardableResult func showCloudLogin(
    _ account: Account, restoring: SettingsArchive.Connection?,
    didRestore: (() -> Void)? = nil
  )
    -> Bool
  {
    if let cloudWindow {
      cloudWindow.present()
      return false
    }
    guard account.maySignIn else { return false }
    let login = CloudLoginWindow(
      self, account: account, restoring: restoring, didRestore: didRestore)
    cloudWindow = login
    login.present()
    return true
  }
}

private struct CloudLoginView: View {
  @ObservedObject var flow: CloudLoginWindow
  @State private var confirmRevocation = false
  let model: Manager
  let restoring: SettingsArchive.Connection?
  var body: some View { content.background(Color(nsColor: .windowBackgroundColor)) }

  @ViewBuilder private var content: some View {
    if case .editing = flow.phase {
      Editor(
        model: model, account: flow.draft, close: { flow.window.close() }, restoring: restoring,
        signIn: flow.again, inLoginWindow: true
      )
      .frame(minWidth: 356, minHeight: 315)
    } else {
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 6) {
          Label(flow.draft.profile.kind.label, systemImage: "person.crop.circle")
            .font(.title2.weight(.semibold))
          Text(L("Somente leitura")).font(.callout).foregroundStyle(.secondary)
        }.padding(20)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            details
          }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        Divider()
        HStack {
          controls
        }.padding(16)
      }.frame(minWidth: 370, minHeight: 310)
    }
  }

  @ViewBuilder private var microsoftChoice: some View {
    if flow.offersLibrary {
      Picker(L("Unidade"), selection: $flow.selectLibrary) {
        Text(L("OneDrive principal")).tag(false)
        Text("SharePoint").tag(true)
      }.pickerStyle(.segmented)
      if flow.needsLibraryID {
        TextField(L("Endereço do site ou ID da biblioteca"), text: $flow.libraryText)
          .textFieldStyle(.roundedBorder).privacySensitive()
        Text(
          L(
            "Use https://empresa.sharepoint.com/sites/Equipe ou o ID que começa com “b!”. Evite links de compartilhamento."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
      }
    }
    if flow.site != nil {
      Text(
        L(
          "O rclone abrirá o navegador duas vezes. Primeiro, autorize a leitura dos sites da conta corporativa (Sites.Read.All). Depois, conecte uma biblioteca."
        ))
      Text(
        L(
          "O Mountly descarta o acesso de busca. A permissão pode permanecer na Microsoft. Para pular a busca, use o ID."
        )
      )
      .font(.callout).foregroundStyle(.secondary)
    } else if flow.needsLibraryID || flow.draft.usesSharePoint {
      Text(
        L(
          "A Microsoft pede permissão para ler todos os arquivos aos quais sua conta tem acesso. O Mountly monta só a biblioteca indicada. A organização pode exigir aprovação."
        )
      )
      .font(.callout)
    }
  }

  @ViewBuilder private var dropboxChoice: some View {
    if flow.draft.dropboxAppKey == nil {
      Text(
        L(
          "Use a App key pública do seu aplicativo Dropbox. Mantenha a App secret fora deste formulário."
        )
      )
      .font(.callout)
      TextField("App key", text: $flow.appKeyText)
        .textFieldStyle(.roundedBorder).privacySensitive()
      Link(
        L("Abrir o console do Dropbox"),
        destination: URL(string: "https://www.dropbox.com/developers/apps")!)
    }
    Text(L("Habilite acesso de cliente público e somente estas permissões de leitura."))
    Text(verbatim: "account_info.read · files.metadata.read · files.content.read")
      .font(.callout.monospaced()).textSelection(.enabled)
    Text(
      L(
        "O navegador vai mostrar um código de uso único. A autorização fica nas Chaves deste Mac ao salvar."
      )
    )
    .font(.callout).foregroundStyle(.secondary)
  }

  @ViewBuilder private var details: some View {
    switch flow.phase {
    case .introduction:
      if let address = flow.draft.requiredCloudAddress ?? flow.draft.cloudAddress {
        Text(L("Entre com a mesma conta para manter o destino."))
        addressText(address)
        if let destination = flow.draft.cloudDestination { addressText(destination) }
      } else {
        Text(L("Login experimental")).font(.headline)
      }
      if flow.isDropbox {
        dropboxChoice
        if flow.canRevoke {
          Button(L("Revogar acesso no Dropbox…"), role: .destructive) { confirmRevocation = true }
            .alert(L("Revogar o acesso desta conexão?"), isPresented: $confirmRevocation) {
              Button(L("Cancelar"), role: .cancel) {}
              Button(L("Revogar acesso"), role: .destructive, action: flow.revoke)
            } message: {
              Text(
                L(
                  "A autorização desta conexão será desativada no Dropbox. Os arquivos permanecem no servidor. Para voltar a montar, entre novamente e salve."
                ))
            }
        }
      } else {
        microsoftChoice
        if flow.site == nil {
          Text(
            L(
              "O rclone abrirá o navegador padrão. Autorize a leitura dos arquivos e confira a conta ao voltar."
            ))
          Text(
            L(
              "O Mountly guarda a autorização separada dos seus outros remotos. É preciso ter o rclone instalado."
            )
          ).foregroundStyle(.secondary)
        }
      }
    case .libraries(let catalog):
      SharePointLibraryList(flow: flow, catalog: catalog)
    case .enterCode:
      Text(L("Concluir no Dropbox")).font(.headline)
      Text(
        L(
          "Confira as permissões no navegador e cole aqui o código exibido pelo Dropbox. O código vale para esta tentativa por até dez minutos."
        ))
      SecureField(L("Código de uso único"), text: $flow.code).textFieldStyle(.roundedBorder)
        .privacySensitive().onSubmit { flow.submit() }
    case .revoking:
      ProgressView(L("Revogando o acesso…")).controlSize(.small)
    case .revoked:
      Text(L("Acesso revogado. Entre novamente para usar esta conexão."))
    case .revocationUnknown:
      Text(
        L(
          "Não foi possível confirmar a revogação. Confira os aplicativos conectados no Dropbox antes de repetir."
        ))
    case .waiting, .stopping:
      HStack {
        ProgressView().controlSize(.small)
        Text(flow.isDropbox ? L("Conferindo a conta…") : L("Aguardando o navegador…")).font(
          .headline)
      }
      if !flow.isDropbox {
        Text(
          L(
            "Volte a esta janela depois de autorizar. Se fechou o navegador, cancele e tente novamente. O prazo é de três minutos."
          ))
      }
    case .failed(let message):
      Label(L("Não foi possível entrar."), systemImage: "exclamationmark.triangle").font(.headline)
      Text(verbatim: message)
      if flow.isDropbox { dropboxChoice } else { microsoftChoice }
    case .review(let approval):
      Text(L("Confira a conta")).font(.headline)
      addressText(approval.address)
      if let destination = approval.destination { addressText(destination) }
      Text(
        L("Confira também a pasta no formulário. Clique em Salvar para manter o acesso neste Mac."))
    case .editing: EmptyView()
    }
  }

  private func addressText(_ value: String) -> some View {
    Text(verbatim: value).font(.body.weight(.semibold)).textSelection(.enabled)
      .privacySensitive().fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var controls: some View {
    switch flow.phase {
    case .introduction, .failed:
      Button(L("Voltar"), action: flow.edit).keyboardShortcut(.cancelAction)
      Spacer()
      Button(
        flow.site == nil ? L("Continuar no navegador") : L("Buscar bibliotecas…"),
        action: flow.start
      )
        .buttonStyle(.borderedProminent).disabled(!flow.canStart)
    case .libraries:
      Button(L("Voltar"), action: flow.cancel).keyboardShortcut(.cancelAction)
      Spacer()
      Button(L("Conectar biblioteca…"), action: flow.connectLibrary)
        .buttonStyle(.borderedProminent).disabled(flow.selectedLibrary == nil)
    case .enterCode:
      Button(L("Cancelar"), action: flow.cancel).keyboardShortcut(.cancelAction)
      Spacer()
      Button(L("Conferir conta"), action: flow.submit)
        .buttonStyle(.borderedProminent).disabled(flow.code.isEmpty)
    case .revoking:
      Spacer()
    case .revoked, .revocationUnknown:
      Spacer()
      Button(L("Voltar"), action: flow.cancel).keyboardShortcut(.cancelAction)
    case .waiting, .stopping:
      Spacer()
      Button(L("Cancelar"), action: flow.cancel).keyboardShortcut(.cancelAction)
    case .review:
      Button(L("Voltar"), action: flow.cancel).keyboardShortcut(.cancelAction)
      Spacer()
      Button(L("Usar esta conta"), action: flow.confirm).buttonStyle(.borderedProminent)
    case .editing: EmptyView()
    }
  }
}

private struct SharePointLibraryList: View {
  @ObservedObject var flow: CloudLoginWindow
  let catalog: SharePointCatalog

  var body: some View {
    let choices = flow.libraries
    Text(L("Escolha uma biblioteca")).font(.headline)
    Text(verbatim: catalog.address).privacySensitive().textSelection(.enabled)
    Text(
      L(
        "Entre de novo com a mesma conta. A Microsoft pede acesso de leitura a todos os arquivos disponíveis para ela. O Mountly monta só a biblioteca escolhida."
      )
    )
    .font(.callout).foregroundStyle(.secondary)
    TextField(L("Filtrar por nome ou endereço"), text: $flow.libraryFilter)
      .textFieldStyle(.roundedBorder).privacySensitive()
    if choices.isEmpty {
      Text(L("Nenhuma biblioteca corresponde ao filtro.")).foregroundStyle(.secondary)
    } else {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(choices) { choice in
          let selected = choice.id == flow.selectedLibrary
          Button {
            flow.selectedLibrary = choice.id
          } label: {
            HStack(alignment: .top, spacing: 9) {
              Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
              VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: choice.title).fontWeight(.medium)
                Text(verbatim: choice.location).font(.caption).foregroundStyle(.secondary)
              }.fixedSize(horizontal: false, vertical: true).privacySensitive()
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            .background(
              RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(selected ? 0.12 : 0))
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(selected ? .isSelected : [])
        }
      }
    }
  }
}
