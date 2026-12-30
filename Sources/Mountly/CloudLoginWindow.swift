import AppKit
import MountCore
import SwiftUI

/// Authentication must outlive a transient menu that loses focus when the
/// browser opens. The window owns exactly one draft until a normal editor save.
@MainActor final class CloudLoginWindow: NSObject, NSWindowDelegate, ObservableObject {
  typealias Login = @Sendable (Account, SharePointID?) async throws -> CloudApproval
  enum Phase {
    case introduction, waiting, stopping
    case failed(String)
    case review(CloudApproval)
    case editing
  }
  let window: NSWindow
  private weak var manager: Manager?
  private let login: Login
  private var didRestore: (() -> Void)?
  private var task: Task<Void, Never>?
  private var closed = false
  var working: Bool { task != nil }
  private(set) var draft: Account
  @Published private(set) var phase: Phase = .introduction
  @Published var selectLibrary = false
  @Published var libraryText = ""
  var offersLibrary: Bool {
    draft.profile.kind == .onedrive && draft.cloudAddress == nil
      && draft.requiredCloudAddress == nil
  }
  var needsLibraryID: Bool { offersLibrary && selectLibrary }
  var canStart: Bool { !needsLibraryID || SharePointID(libraryText) != nil }

  init(
    _ manager: Manager, account: Account, restoring: SettingsArchive.Connection? = nil,
    didRestore: (() -> Void)? = nil,
    login: @escaping Login = { try await CloudApproval.request(for: $0, library: $1) }
  ) {
    self.manager = manager
    draft = account
    self.login = login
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
    window.setContentSize(NSSize(width: 414, height: account.profile.kind == .onedrive ? 452 : 340))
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
    task?.cancel()
    window.contentViewController = nil
    phase = .introduction
    draft = Account(Profile())
    libraryText = ""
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
    phase = .waiting
    task = Task { [draft] in
      defer {
        self.task = nil
        self.releaseIfClosed()
      }
      do {
        try Task.checkCancellation()
        let result = try await self.login(draft, library)
        try Task.checkCancellation()
        guard !self.closed else { return }
        self.phase = .review(result)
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

  func cancel() {
    guard !closed else { return }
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
        TextField(L("ID da biblioteca do SharePoint"), text: $flow.libraryText)
          .textFieldStyle(.roundedBorder).privacySensitive()
        Text(
          L(
            "Peça o ID da unidade do Microsoft Graph ao administrador. Use o ID que começa com “b!” e evite links de compartilhamento."
          )
        )
        .font(.callout).foregroundStyle(.secondary)
      }
    }
    if flow.needsLibraryID || flow.draft.usesSharePoint {
      Text(
        L(
          "A Microsoft pede permissão para ler todos os arquivos aos quais sua conta tem acesso. O Mountly monta só a biblioteca indicada. A organização pode exigir aprovação."
        )
      )
      .font(.callout)
    }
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
      microsoftChoice
      Text(
        L(
          "O rclone abrirá o navegador padrão. Autorize a leitura dos arquivos e confira a conta ao voltar."
        ))
      Text(
        L(
          "O Mountly guarda a autorização separada dos seus outros remotos. É preciso ter o rclone instalado."
        )
      ).foregroundStyle(.secondary)
    case .waiting, .stopping:
      HStack {
        ProgressView().controlSize(.small)
        Text(L("Aguardando o navegador…")).font(.headline)
      }
      Text(
        L(
          "Volte a esta janela depois de autorizar. Se fechou o navegador, cancele e tente novamente. O prazo é de três minutos."
        ))
    case .failed(let message):
      Label(L("Não foi possível entrar."), systemImage: "exclamationmark.triangle").font(.headline)
      Text(verbatim: message)
      microsoftChoice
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
      Button(L("Continuar no navegador"), action: flow.start)
        .buttonStyle(.borderedProminent).disabled(!flow.canStart)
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
