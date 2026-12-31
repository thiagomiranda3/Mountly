import Foundation
import Testing

@testable import MountCore

@Test(arguments: [Provider.ftp, .ftps, .implicitFTPS])
func ftpSingleWriterIsBoundToTheReviewedFolder(_ kind: Provider) throws {
  var p = Profile()
  p.name = "Synthetic"
  p.host = "127.0.0.1"
  p.user = "fixture"
  p.kind = kind
  p.port = 65534
  p.root = "café"
  p.allowPlain = true
  try p.validate()
  #expect(!p.exclusiveFTPWriter && !p.canWrite)
  p.readOnly = false
  p.autoUpload = true
  p.localEdits = true
  func refused(_ draft: Profile) throws {
    #expect(draft.needsFTPConfirmation)
    #expect(draft.requestsWriteAccess && draft.requestsEditingDisk)
    #expect(!draft.canWrite && !draft.writableDisk)
    let account = Account(draft)
    let error = #expect(throws: Failure.self) { _ = try Storage(account) }
    #expect(error?.status == 403)
    #expect(throws: Failure.self) {
      try account.saveCredentials { _, _ in Issue.record("Unconfirmed profile saved") }
    }
    let remote = Remote(account)
    let command = #expect(throws: Failure.self) { try remote.ftpCommand(["NOOP"]) }
    #expect(command?.status == 403)
    #expect(remote.requests == 0)
  }
  let legacy = try JSONEncoder().encode(p)
  #expect(!String(decoding: legacy, as: UTF8.self).contains("ftpWriterTarget"))
  try refused(JSONDecoder().decode(Profile.self, from: legacy))
  p.exclusiveFTPWriter = true
  try p.validate()
  #expect(p.canWrite && p.writableDisk && p.exclusiveFTPWriter)
  let confirmed = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
  try confirmed.validate()
  #expect(confirmed.canWrite && confirmed.exclusiveFTPWriter)
  for change: (inout Profile) -> Void in [
    { $0.id = UUID() }, { $0.user += "2" }, { $0.port -= 1 }, { $0.host = "localhost" },
    { $0.root += "/team" }, { $0.root = "cafe\u{301}" },
    { $0.kind = kind == .ftps ? .implicitFTPS : .ftps },
    {
      $0.readOnly = true
      $0.readOnly = false
    },
  ] {
    var other = confirmed
    change(&other)
    try refused(other)
  }
  var renamed = confirmed
  renamed.name = "New label"
  renamed.catalogRevision = UUID()
  renamed.bandwidth = 100
  #expect(renamed.exclusiveFTPWriter)
  try renamed.validate()
  let exported = try ConnectionTemplate(confirmed).encoded()
  let imported = try ConnectionTemplate.read(exported).profile
  #expect(imported.readOnly && !imported.exclusiveFTPWriter)
  #expect(!String(decoding: exported, as: UTF8.self).contains("ftpWriterTarget"))
  p.exclusiveFTPWriter = false
  try refused(p)
  p.readOnly = true
  try p.validate()
  let reader = Remote(Account(p))
  #expect(throws: Failure.self) { try reader.ftpCommand(["NOOP"]) }
  #expect(reader.requests == 0)
}
