#if DEBUG || MOUNTLY_BENCH
  import MountCore
  import SwiftUI

  @MainActor func capture(_ view: some View, _ name: String) throws {
    guard ProcessInfo.processInfo.environment["MOUNTLY_RENDER"] != nil else { return }
    let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
    host.frame.size = host.fittingSize
    host.layoutSubtreeIfNeeded()
    try savePreview(host, name: name)
  }

  @MainActor func savePreview(_ host: NSView, name: String) throws {
    guard let folder = ProcessInfo.processInfo.environment["MOUNTLY_RENDER"] else { return }
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
      throw Failure("Invalid view size")
    }
    host.cacheDisplay(in: host.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(
      to: URL(filePath: folder).appendingPathComponent(name + ".png"))
  }

  @MainActor private func exerciseEditorLayouts(_ model: Manager) throws {
    var stub = Profile()
    stub.name = "Mountly smoke test"
    stub.host = "localhost"
    stub.user = "test"
    stub.kind = .dav
    let fake = Account(stub, secret: UUID().uuidString)
    try model.save(fake)
    let restored = try model.account(for: Summary(stub))
    try model.remove(stub.id)
    guard restored.secret == fake.secret else { throw Failure("Keychain roundtrip") }
    try capture(Panel(model: model), "empty")
    guard let token = model.beginVaultOperation(), model.busy,
      model.beginVaultOperation() == nil
    else { throw Failure("Vault did not block concurrent quit or replacement") }
    model.finishVaultOperation(UUID())
    guard model.vaultOperation == token else { throw Failure("Unexpected vault completion") }
    model.finishVaultOperation(token)
    guard model.vaultOperation == nil else { throw Failure("Vault did not release the app") }
    try capture(LocalVaultPane(model: model), "vault-create")
    try capture(LocalVaultPane(model: model, operation: .verify), "vault-verify")
    let reference = try VaultReference("MV1-" + String(repeating: "2ae8c6f0", count: 8))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    guard VaultReferenceView.copy(reference, to: board),
      board.string(forType: .string) == reference.text
    else { throw Failure("Incomplete vault ID") }
    try capture(VaultReferenceView(value: reference).padding(20).frame(width: 444), "vault-id")
    try capture(LocalVaultPane(model: model, operation: .restore), "vault-restore")
    try capture(LocalVaultPane(model: model, operation: .s3), "vault-s3")
    try capture(LocalVaultPane(model: model, operation: .verify, checkS3: true), "vault-s3-read")
    var vaultProfile = Profile()
    vaultProfile.kind = .s3
    vaultProfile.host = "s3.example.invalid"
    vaultProfile.port = 9443
    vaultProfile.bucket = "media"
    vaultProfile.name = "Acervo"
    vaultProfile.root = "Equipe/Projetos"
    let location = VaultS3Location(
      vaultProfile, prefix: "Mountly-5b4fdcdd-2e23-4e4d-a295-bcc75c27da13")
    guard location.address == "s3.example.invalid:9443",
      location.path == "s3://media/Equipe/Projetos/Mountly-5b4fdcdd-2e23-4e4d-a295-bcc75c27da13/"
    else { throw Failure("Incomplete S3 vault target") }
    try capture(
      VaultS3Review(target: location, summary: "8 · 4,2 MB", reference: reference)
        .padding(20).frame(width: 444), "vault-s3-review")

    for done in [false, true] {
      try capture(
        VStack(alignment: .leading, spacing: 16) {
          VaultS3CheckReview(
            target: location, summary: String(format: L("%d objetos"), 8) + " · 4,2 MB",
            complete: done)
          VaultS3CheckActions(complete: done, back: {}, save: {}, verify: {})
        }
        .padding(20).frame(width: 444), done ? "vault-s3-checked" : "vault-s3-check")
    }
    let lookup = BatchPartLayout(
      profile: vaultProfile,
      key: "Mountly-5b4fdcdd-2e23-4e4d-a295-bcc75c27da13/86g9v8b5vrkhptf79cna0ar7fg"
    ) {
      BatchPartTotal(
        started: Date(timeIntervalSince1970: 1_798_693_321), suffix: "e84cb3f8cc12", count: 1,
        bytes: 8 << 20)
    } controls: {
      HStack {
        Button(L("Atualizar")) {}
        Spacer()
        Button(L("Fechar")) {}
      }
    }
    guard NSHostingView(rootView: lookup).fittingSize.height <= 510 else {
      throw Failure("Batch upload information exceeded its sheet")
    }
    try capture(lookup, "s3-pending-parts")
    vaultProfile.root = Array(repeating: String(repeating: "a", count: 204), count: 4)
      .joined(separator: "/")
    let longTarget = VaultS3Location(vaultProfile, prefix: "Mountly-" + UUID().uuidString)
    let longReview = VaultS3Review(
      target: longTarget, summary: L("1 arquivo"), reference: reference
    )
    .padding(20).frame(width: 444)
    guard NSHostingView(rootView: longReview).fittingSize.height <= 470 else {
      throw Failure("Long S3 prefix hid confirmation buttons")
    }
    try capture(longReview, "vault-s3-long")
    for kind in [Provider.sftp, .dav, .ftp, .ftps, .implicitFTPS, .s3, .nfs, .smb] {
      var profile = Profile()
      profile.port = kind.port
      profile.kind = kind
      for width in [CGFloat(335), 368] {
        func editor(_ expanded: Bool) -> some View {
          Editor(model: model, account: Account(profile), close: {}, advanced: expanded)
            .frame(width: width)
        }
        let small = NSHostingView(rootView: editor(false)).fittingSize
        let large = NSHostingView(rootView: editor(true)).fittingSize
        guard small.height == large.height, small.height > 0 else {
          throw Failure("Unstable connection limits layout for " + kind.rawValue)
        }
        if kind.native && width == 368 {
          try capture(editor(false), kind == .nfs ? "nfs" : "smb")
          if kind == .smb {
            var native = profile
            native.name = "Estúdio"
            let check = ShareCheck()
            model.shareChecks[native.id] = check
            let details = VolumeDetails(model: model, summary: Summary(native), back: {})
            try capture(details, "share-check")
            check.local = URL(
              filePath: "/Volumes/Local/Gravação · teste com nome muito extenso.mov")
            check.remote = URL(filePath: "/Volumes/Studio/Gravação.mov")
            check.result = ShareCheck.Report(
              local: (1_048_811_931_246, String(repeating: "fa2c", count: 16)),
              remote: (1_048_811_931_246, String(repeating: "bd15", count: 16)))
            try capture(details, "share-difference")
            model.shareChecks[native.id] = nil
          }
        }
        if kind.protectedFTP && width == 368 {
          try capture(editor(false), kind == .implicitFTPS ? "implicit-ftps" : "ftps")
          if kind == .ftps {
            var draft = profile
            draft.name = "Estúdio"
            draft.host = "files.example"
            draft.user = "demo"
            draft.readOnly = false
            draft.protectFinderDeletes = true
            var old = draft
            old.catalogRevision = UUID()
            old.localEdits = true
            old.autoUpload = true
            var reviewed = old
            reviewed.exclusiveFTPWriter = true
            guard Summary(reviewed).matches(old), !old.canWrite, reviewed.canWrite else {
              throw Failure("Legacy FTP profile mismatch")
            }
            try capture(
              Editor(model: model, account: Account(draft), close: {}).frame(width: width),
              "ftp-writer")
          }
        }
        if kind == .sftp && width == 368 {
          try capture(editor(false), "edit")
          try capture(editor(true), "limits")
        }
      }
    }
  }

  /// Keep the fixture IDs here so a failed run can always eject its own
  /// volumes. Split large async scenarios to bound compiler memory under
  /// Thread Sanitizer and keep the benchmark build independent of DEBUG.
  @MainActor func smokeTest(_ model: Manager) async {
    var ids = [UUID]()
    do {
      try await Task.sleep(for: .milliseconds(200))
      guard NSApp.activationPolicy() == .accessory else { throw Failure("Dock icon enabled") }
      if let lab = ProcessInfo.processInfo.environment["MOUNTLY_WARNING_FOLDER"] {
        try await exerciseInterruptedReads(model, ids: &ids, lab: lab)
        exit(0)
      }
      #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let mode = env["MOUNTLY_PROMISE_WINDOW"] {
          try await PromiseWindowProbe().run(mode)
          exit(0)
        }
        try await exerciseMenuFixtures(model, ids: &ids, env: env)
        if env["MOUNTLY_MANAGER_TEST"] == "1", let values = env["MOUNTLY_TEST_PORTS"],
          let hosts = env["MOUNTLY_TEST_HOSTS"]
        {
          try await exerciseMountedProfiles(
            model, ids: &ids, env: env, values: values, hosts: hosts)
          exit(0)
        }
        if env["MOUNTLY_EDIT_SMOKE"] == "1", let port = env["MOUNTLY_BENCH_SFTP"].flatMap(Int.init),
          let known = env["MOUNTLY_TEST_HOSTS"]
        {
          try await exerciseEditableDisk(model, ids: &ids, env: env, port: port, known: known)
          exit(0)
        }
      #endif
      if let delay = ProcessInfo.processInfo.environment["MOUNTLY_BENCH_SECONDS"].flatMap(Int.init),
        delay >= 5
      {
        try await exerciseMountBenchmark(model, ids: &ids, delay: delay)
        exit(0)
      }
      try exerciseEditorLayouts(model)
      try await exerciseDemo(model, ids: &ids)
      exit(0)
    } catch {
      // Smoke cases must leave no event observer waiting for a modal response.
      print("FAIL", error)
      for id in ids {
        model.automatic[id]?.pause()
        await model.eject(id)
        try? model.remove(id)
      }
      exit(1)
    }
  }
#endif
