import Foundation
import Testing

@testable import MountCore

@Test func editorMarkersUseOnlySiblingNames() throws {
  var p = Profile()
  p.kind = .dav
  p.readOnly = false
  #expect(EditorSignal("Document.docx", profile: p) == nil)
  p.localEdits = true
  #expect(EditorSignal("~$cument.docx", profile: p) == nil)
  #expect(EditorSignal(".~lock.Document.docx#", profile: p) == nil)
  for (name, marker) in [
    ("Relatório/Document.docx", "~$cument.docx"),
    ("Relatório/Abcument.docx", "~$cument.docx"),
    ("Abcdefg.DOCX", "~$bcdefg.DOCX"),
    ("Budget.rtf", "~$Budget.rtf"),
    ("Plan and rows.xlsx", "~$Plan and rows.xlsx"),
    ("Visão.odt", ".~lock.Visa\u{303}o.odt#"),
    ("Report.odp", "~$Report.odp"),
    ("Notes.txt", ".~lock.Notes.txt#"),
  ] {
    let editor = try #require(EditorSignal(name, profile: p))
    let cache = DirectoryCache()
    let keys = [Entry(name: marker, size: 0)]
    #expect(editor.present(in: keys))
    _ = cache.insert(keys, for: "")
    #expect(throws: EditorSignal.self) { try editor.check(cache[""]) }
    let other = [Entry(name: marker + "-", size: 0), Entry(name: marker, directory: true)]
    _ = cache.insert(other, for: "")
    try editor.check(cache[""])
    #expect(!editor.present(in: other))
  }
  let split = try #require(EditorSignal("A😀bcdefg.docx", profile: p))
  #expect(split.candidates.allSatisfy { !$0.contains("�") })
  let independent = try #require(EditorSignal("Budget.txt", profile: p))
  #expect(!independent.present(in: [Entry(name: "~$Budget.txt", size: 1)]))
}

#if DEBUG
  /// Two independent clients. The second publishes an owner file before
  /// preflight, after STOR or as the original is moved aside.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_EDITOR_SIGNALS"] == "1"))
  func serverEditorSignals() async throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let original = Data("original".utf8)
    let edit = Data("edited!!".utf8)
    let owner = Data("other-editor".utf8)
    let first = root.appendingPathComponent("source")
    let hint = root.appendingPathComponent("owner")
    try original.write(to: first)
    try owner.write(to: hint)
    for (kind, port) in zip(fixtureProviders, ports) {
      var p = Profile()
      p.kind = kind
      p.name = "Editor signals"
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.localEdits = true
      p.autoUpload = true
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix"
      } else {
        p.root = "External-" + kind.rawValue
      }
      let group = "Integrity-Editors"
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      try Remote(Account(p, secret: "test-only")).mkdir(group)
      p.root = p.root.appendingRemote(group)
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let account = Account(p, secret: "test-only")
      let peer = Remote(account)
      let volume = try Storage(account)
      for (name, marker, stage) in [
        ("Document.docx", "~$cument.docx", ""),
        ("Resumo.xlsx", "~$Resumo.xlsx", ""),
        ("Tabela.ods", ".~lock.Tabela.ods#", ""),
        ("Slides.pptx", "~$Slides.pptx", "moving"),
        ("Ação.odt", ".~lock.Ação.odt#", "moved"),
        ("Other.docx", "~$Else.docx", "unrelated"),
      ] {
        if kind == .s3 && (stage == "moving" || stage == "moved") { continue }
        try peer.call(p.url(name), upload: first)
        volume.refresh()
        let previous = try await volume.stat(name)
        let job = try Journal(
          profile: p, path: name, size: Int64(edit.count),
          version: previous.etag, base: root)
        try edit.write(to: job.file)
        let proof = try fileDigest(job.file)
        try job.beginUpload(proof)
        let location = try p.url(marker)
        if stage.isEmpty || stage == "unrelated" {
          try peer.call(location, upload: hint)
        } else {
          try await volume.observeWriteStages { step in
            guard step == stage else { return }
            do { try Remote(account).call(location, upload: hint) } catch { Issue.record(error) }
          }
        }
        let before = volume.transportHealth
        let allowed = stage == "unrelated"
        do {
          try await volume.apply(
            .put(job.file, previous), to: name, expected: proof,
            baseline: fileDigest(first), journal: job)
          #expect(allowed, "Overwrote \(kind) \(name) while a marker existed")
        } catch let signal as EditorSignal {
          #expect(!allowed && stage != "moved")
          #expect(signal.path == name && signal.conflict.status == 412)
          #expect(signal.localizedDescription.contains(name))
        } catch let issue as Failure {
          #expect(!allowed)
          #expect(stage == "moved" && issue.status == 502)
          #expect(issue.localizedDescription.contains(name))
        }
        if stage.isEmpty {
          #expect(volume.transportHealth.requests == before.requests + 1)
        }
        let listing = try peer.list("")
        let doc = try #require(listing.first { $0.name == name })
        let signal = try #require(listing.first { $0.name == marker })
        #expect(try peer.read(name, entry: doc, at: 0, count: 8) == (allowed ? edit : original))
        #expect(try peer.read(marker, entry: signal, at: 0, count: owner.count) == owner)
        #expect(try Data(contentsOf: job.file) == edit)
        print("EDITOR", kind.rawValue, name, stage, allowed ? "independent" : "retained")
      }
    }
  }
#endif
