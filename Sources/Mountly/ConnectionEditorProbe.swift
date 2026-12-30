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

    var present: (() -> Void)?
    var server: Binding<String>?
    var region: Binding<String>?
    private var account: Binding<Account>?
    private var status: Binding<String?>?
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
      account: Binding<Account>, status: Binding<String?>, running: Binding<Task<Void, Never>?>,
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

    func test() async throws -> ConnectionResult {
      queries += 1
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
      for width in Array(repeating: [CGFloat(335), 368], count: 6).joined() {
        let probe = ConnectionEditorProbe()
        try await probe.run(model, width: width)
      }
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
        expected
          == L(
            "Acesso confirmado. Nenhum item visível nessa pasta. Confira o prefixo antes de salvar."
          ), !closed
      else { throw Failure("A stale response replaced current status") }
      start?()
      try await wait { queries == 3 && running?.wrappedValue == nil }
      guard
        status?.wrappedValue?.contains(L("Confira o endpoint, a região e o nome do bucket."))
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
