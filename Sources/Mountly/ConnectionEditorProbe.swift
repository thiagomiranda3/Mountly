#if DEBUG
  import MountCore
  import SwiftUI

  extension EnvironmentValues {
    @Entry var connectionProbe: ConnectionEditorProbe? = nil
  }

  /// Real editor and bindings, inert accounts and an intentionally late reply.
  @MainActor final class ConnectionEditorProbe {
    private struct Example: View {
      let model: Manager
      let account: Account
      let probe: ConnectionEditorProbe
      @State var visible = true
      var body: some View {
        Group {
          if visible {
            Editor(model: model, account: account) { probe.closed = true }
          } else {
            Color.clear.frame(height: 1)
          }
        }
        .onAppear { probe.visible = $visible }
        .environment(\.connectionProbe, probe)
        .background(Color(nsColor: .windowBackgroundColor))
      }
    }

    var sshHelp: Binding<Bool>?
    var knownHosts: Binding<String>?
    var privateKey: Binding<String>?
    var sshSecret: Binding<String>?
    var present: (() -> Void)?
    var server: Binding<String>?
    var region: Binding<String>?
    private var account: Binding<Account>?
    private var status: Binding<EditorFeedback?>?
    private var running: Binding<Task<Void, Never>?>?
    private var start: (() -> Void)?
    private var cancel: (() -> Void)?
    private var visible: Binding<Bool>?
    private var shown = 0
    private var setup: Binding<S3Setup>?
    private var service: Binding<S3Setup.Service>?
    private var apply: (() -> Void)?
    private var back: (() -> Void)?
    private var previews = 0
    private var closed = false
    private var queries = 0
    private var cancelled = 0
    private var late: CheckedContinuation<Void, Never>?
    private var returned = false

    func form(
      account: Binding<Account>, status: Binding<EditorFeedback?>,
      running: Binding<Task<Void, Never>?>,
      start: @escaping () -> Void, cancel: @escaping () -> Void
    ) {
      self.account = account
      self.status = status
      self.running = running
      self.start = start
      self.cancel = cancel
      shown += 1
    }

    func preview(
      draft: Binding<S3Setup>, service: Binding<S3Setup.Service>, apply: @escaping () -> Void,
      cancel: @escaping () -> Void
    ) {
      self.setup = draft
      self.service = service
      self.apply = apply
      self.back = cancel
      previews += 1
    }

    private let sampleKey = "SHA256:" + String(repeating: "Ab1", count: 14) + "M"

    func test() async throws -> ConnectionResult {
      queries += 1
      if account?.wrappedValue.profile.kind == .sftp {
        switch queries {
        case 1: throw SSHHostIssue(reason: .missing, fingerprint: sampleKey)
        case 2: throw SSHHostIssue(reason: .changed, fingerprint: sampleKey)
        case 3: return .verifiedSSH(sampleKey)
        default: throw Failure("Fixture", 403)
        }
      }
      let index = queries
      if index == 2 { return .emptyPrefix }
      if index == 3 { throw Failure("Example", 404) }
      do {
        try await Task.sleep(for: .seconds(8))
        throw Failure("Expected cancellation")
      } catch is CancellationError {
        cancelled += 1
        if index == 1 {
          await withCheckedContinuation { late = $0 }
          returned = true
        }
        return .available
      }
    }

    private func release() {
      late?.resume()
      late = nil
    }
    private func wait(_ predicate: () -> Bool, line: UInt = #line) async throws {
      for _ in 0..<220 {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(12))
      }
      throw Failure(
        "Editor did not settle at \(line) queries=\(queries) cancelled=\(cancelled) running=\(running?.wrappedValue != nil) shown=\(shown) closed=\(closed)"
      )
    }

    static func exercise(_ model: Manager) async throws {
      for width in [CGFloat(335), 368] {
        try await ConnectionEditorProbe().runSSH(model, width: width)
      }
      for width in Array(repeating: [CGFloat(335), 368], count: 6).joined() {
        let probe = ConnectionEditorProbe()
        try await probe.run(model, width: width)
      }
    }

    private func runSSH(_ model: Manager, width: CGFloat) async throws {
      var p = Profile()
      p.kind = .sftp
      p.name = "Estúdio"
      p.port = 2222
      p.host = "files.example"
      p.user = "example"
      p.key = "~/Documents/Example"
      let draft = Account(p, secret: "Example")
      let host = NSHostingView(
        rootView: Example(model: model, account: draft, probe: self).frame(width: width))
      let panel = NSPanel(
        contentRect: NSRect(origin: .zero, size: host.fittingSize),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      panel.isReleasedWhenClosed = false
      panel.contentView = host
      defer {
        panel.close()
        start = nil
        cancel = nil
      }
      func show(_ label: String) async throws {
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard abs(size.width - width) < 1, size.height > 240, size.height < 760 else {
          throw Failure("SSH form sizing \(size)")
        }
        panel.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        try savePreview(host, name: "ssh-editor-\(label)-\(Int(width))")
      }
      try await wait { shown == 1 && self.sshSecret != nil }
      guard let old = sshSecret, let account, let privateKey, let sshHelp else {
        throw Failure("Missing SSH fields")
      }
      sshHelp.wrappedValue = true
      try await show("help")
      guard queries == 0, old.wrappedValue == draft.secret else {
        throw Failure("SSH guide made a request")
      }
      sshHelp.wrappedValue = false
      privateKey.wrappedValue = ""
      old.wrappedValue = "Delayed"
      guard account.wrappedValue.secret.isEmpty else {
        throw Failure("Late passphrase became a password")
      }
      try await show("form")
      sshSecret?.wrappedValue = "Sample"
      guard account.wrappedValue.secret == "Sample" else {
        throw Failure("Password field did not renew")
      }
      knownHosts?.wrappedValue = "~/Documents/known_hosts"
      guard account.wrappedValue.secret.isEmpty else {
        throw Failure("New trust file retained old password")
      }
      try await Task.sleep(for: .milliseconds(70))
      for (n, label) in ["missing", "changed", "verified", "failure"].enumerated() {
        start?()
        try await wait {
          queries == n + 1 && running?.wrappedValue == nil && status?.wrappedValue != nil
        }
        guard let result = status?.wrappedValue, result.success == (n == 2),
          result.fingerprint == (n == 3 ? nil : sampleKey)
        else {
          throw Failure("Unexpected SSH feedback \(n)")
        }
        try await show(label)
      }
      guard !closed, model.profiles.isEmpty, model.mounts.isEmpty else {
        throw Failure("SSH check persisted changes")
      }
      print(
        "PASS SSH form controls, late passphrase, absent, changed, verified, discarded fingerprint",
        Int(width))
    }

    private func run(_ model: Manager, width: CGFloat) async throws {
      var p = Profile()
      p.kind = .s3
      p.name = "Fotos"
      p.port = 443
      p.bucket = "photos"
      p.root = "2026/Dezembro"
      p.user = "example"
      let initial = Account(p, secret: "Example", token: "Fake")
      let host = NSHostingView(
        rootView: Example(model: model, account: initial, probe: self).frame(width: width))
      let window = NSPanel(
        contentRect: NSRect(origin: .zero, size: host.fittingSize),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = host
      defer {
        release()
        window.close()
        start = nil
        cancel = nil
        present = nil
        apply = nil
        back = nil
      }
      func show(_ label: String) async throws {
        try await Task.sleep(for: .milliseconds(70))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard abs(size.width - width) < 1, size.height > 160, size.height < 760 else {
          throw Failure("Editor size \(size) for \(label)")
        }
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        try savePreview(host, name: "s3-editor-\(label)-\(Int(width))")
      }
      try await wait { shown == 1 && present != nil }
      try await show("form")
      present?()
      try await wait { previews == 1 }
      setup?.wrappedValue.region = "sa-east-1"
      try await show("aws")
      back?()
      try await wait { shown == 2 }
      guard account?.wrappedValue.profile == p, account?.wrappedValue.secret == initial.secret,
        account?.wrappedValue.token == initial.token, queries == 0
      else { throw Failure("Cancel changed draft") }
      present?()
      try await wait { previews == 2 }
      service?.wrappedValue = .r2
      try await wait { setup?.wrappedValue.service == .r2 }
      apply?()
      guard setup?.wrappedValue.endpoint == nil, shown == 2 else {
        throw Failure("Invalid R2 applied")
      }
      setup?.wrappedValue.accountID = String(repeating: "0123456789abcdef", count: 2)
      setup?.wrappedValue.jurisdiction = .eu
      try await show("r2")
      let endpoint = setup?.wrappedValue.endpoint
      apply?()
      try await wait { shown == 3 }
      guard let account, account.wrappedValue.profile.endpoint == endpoint?.server,
        account.wrappedValue.profile.region == "auto", account.wrappedValue.secret.isEmpty,
        account.wrappedValue.profile.user.isEmpty, account.wrappedValue.token.isEmpty, queries == 0
      else { throw Failure("Applied endpoint retained credentials") }
      account.wrappedValue.secret = "For R2 only"
      account.wrappedValue.profile.user = "Example"
      present?()
      try await wait { previews == 3 }
      service?.wrappedValue = .minio
      try await wait { setup?.wrappedValue.service == .minio }
      guard setup?.wrappedValue.endpoint == nil else { throw Failure("Inherited an R2 server") }
      setup?.wrappedValue.server = "storage.example.invalid"
      setup?.wrappedValue.port = "90000"
      apply?()
      guard shown == 3, setup?.wrappedValue.endpoint == nil else {
        throw Failure("Invalid MinIO port applied")
      }
      setup?.wrappedValue.port = "9000"
      try await show("minio")
      setup?.wrappedValue.server = "127.0.0.1"
      setup?.wrappedValue.localHTTP = true
      try await show("minio-local")
      apply?()
      try await wait { shown == 4 }
      guard account.wrappedValue.profile.host == "127.0.0.1",
        account.wrappedValue.profile.port == 9000, account.wrappedValue.profile.allowPlain,
        account.wrappedValue.secret.isEmpty, account.wrappedValue.profile.user.isEmpty, queries == 0
      else { throw Failure("Incorrect MinIO draft") }
      let saved = account.wrappedValue.profile
      account.wrappedValue.secret = "Local only"
      present?()
      try await wait { previews == 4 }
      guard setup?.wrappedValue.service == .minio,
        setup?.wrappedValue.endpoint?.changes(saved) == false
      else { throw Failure("Reopened MinIO as another endpoint") }
      apply?()
      try await wait { shown == 5 }
      guard account.wrappedValue.profile == saved, account.wrappedValue.secret == "Local only",
        queries == 0
      else { throw Failure("Reapplying MinIO changed the draft") }
      server?.wrappedValue = "storage.example.invalid"
      guard !account.wrappedValue.profile.allowPlain else {
        throw Failure("HTTP carried to remote")
      }
      account.wrappedValue.secret = "Manual"
      account.wrappedValue.profile.user = "Example"
      region?.wrappedValue = "custom"
      guard account.wrappedValue.secret.isEmpty, account.wrappedValue.profile.user.isEmpty else {
        throw Failure("Manual region change reused secret")
      }
      server?.wrappedValue = "example.invalid"
      account.wrappedValue.profile.user = "Example"
      account.wrappedValue.secret = "Sample"
      start?()
      try await wait { queries == 1 }
      cancel?()
      try await wait { late != nil && running?.wrappedValue == nil }
      start?()
      try await wait { queries == 2 && running?.wrappedValue == nil && status?.wrappedValue != nil }
      let expected = status?.wrappedValue
      release()
      try await wait { returned }
      try await show("empty")
      guard status?.wrappedValue == expected,
        expected?.message
          == L(
            "Acesso confirmado. Nenhum item visível nessa pasta. Confira o prefixo antes de salvar."
          ), !closed
      else { throw Failure("A stale response replaced current status") }
      start?()
      try await wait { queries == 3 && running?.wrappedValue == nil }
      guard
        status?.wrappedValue?.message.contains(
          L("Confira o endpoint, a região e o nome do bucket."))
          == true
      else { throw Failure("Missing endpoint hint") }
      start?()
      try await wait { queries == 4 }
      visible?.wrappedValue = false
      try await wait { cancelled == 2 }
      guard model.mounts.isEmpty, model.profiles.isEmpty else {
        throw Failure("Testing saved or mounted an account")
      }
      print(
        "PASS S3 endpoint review, unchanged cancel, cleared credentials, stale reply, retry, dismissal",
        Int(width))
    }
  }
#endif
