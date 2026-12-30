import Foundation
import Testing

@testable import MountCore

private func s3Draft() -> Account {
  var p = Profile()
  p.name = "Example"
  p.kind = .s3
  p.port = 443
  p.bucket = "bucket-name"
  p.root = "Café + teste"
  p.user = "sample"
  p.readOnly = false
  p.auto = true
  p.autoUpload = true
  p.localEdits = true
  p.s3Class = .standardIA
  p.changeClassOnReplacement = true
  return Account(p, secret: "before", token: "temporary")
}

private func expectReset(_ value: Account) {
  #expect(value.secret.isEmpty)
  #expect(value.token.isEmpty)
  #expect(value.profile.user.isEmpty)
  #expect(value.profile.key.isEmpty)
  #expect(value.awsSession == nil)
  #expect(value.profile.readOnly)
  #expect(!value.profile.auto)
  #expect(value.profile.localEdits == nil)
  #expect(value.profile.autoUpload == nil)
  #expect(value.profile.s3Class == nil)
  #expect(value.profile.changeClassOnReplacement == nil)
  #expect(throws: Failure.self) { try value.profile.validate() }
}

@Test func s3PresetRegionsRoundTripAndPreserveTheExactPrefix() throws {
  let sample = s3Draft()
  let destinations: [(S3Setup.Service, String, String)] = [
    (.aws, "sa-east-1", "s3.sa-east-1.amazonaws.com"),
    (.wasabi, "us-east-1", "s3.us-east-1.wasabisys.com"),
    (.b2, "us-east-005", "s3.us-east-005.backblazeb2.com"),
  ]
  for (service, region, host) in destinations {
    var setup = S3Setup(service)
    setup.region = region
    let endpoint = try #require(setup.endpoint)
    #expect(endpoint.server == host)
    #expect(endpoint.changes(sample.profile))
    var copy = sample
    copy.awsSession = AWSSession()
    try copy.applyS3Endpoint(endpoint)
    expectReset(copy)
    #expect(copy.profile.id == sample.profile.id)
    #expect(copy.profile.name == sample.profile.name)
    #expect(copy.profile.root.utf8.elementsEqual(sample.profile.root.utf8))
    #expect(copy.profile.bucket == sample.profile.bucket)
    #expect(copy.profile.port == 443 && !copy.profile.allowPlain)
    #expect(copy.profile.region == region)
    #expect(!endpoint.changes(copy.profile))
    #expect(S3Setup(matching: copy.profile) == setup)
    #expect(
      try copy.profile.url("", directory: true)
        == "https://\(host)/bucket-name/Caf%C3%A9%20%2B%20teste/")
    copy.profile.user = "new-key"
    try copy.profile.validate()
    for suggestion in service.regions {
      setup.region = suggestion
      #expect(setup.endpoint != nil)
    }
  }
  #expect(sample.secret == "before" && sample.profile.auto)
}

@Test func s3PresetR2RequiresAccountIDAndPinsJurisdiction() throws {
  let account = String(repeating: "1234abcf", count: 4)
  var setup = S3Setup(.r2)
  for invalid in [
    "", "other.example", " " + account, account + "\n", String(account.dropLast()), account + "1",
    String(repeating: "z", count: 32),
  ] {
    setup.accountID = invalid
    #expect(setup.endpoint == nil)
  }
  for location in S3Setup.Jurisdiction.allCases {
    setup.jurisdiction = location
    setup.accountID = account
    var copy = s3Draft()
    let target = try #require(setup.endpoint)
    try copy.applyS3Endpoint(target)
    expectReset(copy)
    #expect(copy.profile.endpoint == "\(account)\(location.rawValue).r2.cloudflarestorage.com")
    #expect(copy.profile.region == "auto")
    #expect(S3Setup(matching: copy.profile) == setup)
    copy.profile.host += ".example"
    #expect(S3Setup(matching: copy.profile) == nil)
  }
}

@Test func s3PresetRejectsInvalidRegionAndLeavesManualServicesAlone() throws {
  var setup = S3Setup(.aws)
  for invalid in [
    "", "cn-north-1", "us-east-1:9000", "us-east-1.other", "us-east-1/", "auto", "us--x-2",
    "en-\n-9", "us-east-1 ", "us-" + String(repeating: "z", count: 60) + "-1",
  ] {
    setup.region = invalid
    #expect(setup.endpoint == nil)
  }
  var draft = s3Draft()
  draft.profile.host = "s3.us-east-1.wasabisys.com.example"
  #expect(S3Setup(matching: draft.profile) == nil)
  draft.profile.host = ""
  draft.profile.port = 8443
  #expect(S3Setup(matching: draft.profile) == nil)
  try draft.applyS3Endpoint(#require(S3Setup(.aws).endpoint))
  expectReset(draft)
  draft.profile.kind = .sftp
  #expect(throws: Failure.self) { try draft.applyS3Endpoint(#require(S3Setup(.aws).endpoint)) }
}

@Test func s3ManualAndPresetChangesInvalidateCredentialsSynchronously() throws {
  let sample = s3Draft()
  let variants: [(inout Profile) -> Void] = [
    { $0.host = "another.example" }, { $0.port = 9443 }, { $0.allowPlain = true },
    { $0.region = "us-west-2" },
  ]
  for change in variants {
    var value = sample
    value.profile.host = "custom.example"
    value.profile.key = "/test/file"
    value.editServer(change)
    expectReset(value)
  }
  var same = sample
  try same.applyS3Endpoint(#require(S3Setup(.aws).endpoint))
  same.editServer { $0.region = "us-east-1" }
  #expect(same.profile == sample.profile)
  #expect(same.token == sample.token && same.secret == sample.secret)
  var other = sample
  other.profile.kind = .sftp
  other.profile.key = "/test/file"
  other.editServer { $0.port = 2222 }
  #expect(other.profile.user == sample.profile.user)
  #expect(other.secret.isEmpty && other.token.isEmpty && other.profile.key.isEmpty)
}

@Test func s3PresetCannotRouteAWSProfilesToAnotherService() throws {
  var cli = s3Draft()
  cli.useAWSCLI(true)
  expectReset(cli)
  #expect(cli.profile.awsProfile == "default")
  cli.profile.user = "123456789012"
  try cli.profile.validate()
  let saved = cli.profile
  for provider in [S3Setup.Service.b2, .wasabi] {
    let target = try #require(S3Setup(provider).endpoint)
    #expect(throws: Failure.self) { try cli.applyS3Endpoint(target) }
    #expect(cli.profile == saved)
  }
  var setup = S3Setup(.aws)
  setup.region = "sa-east-1"
  try cli.applyS3Endpoint(#require(setup.endpoint))
  expectReset(cli)
  #expect(cli.profile.awsProfile == "")
  cli.useAWSCLI(false)
  #expect(cli.profile.awsProfile == nil)
  expectReset(cli)
}

@Test func s3PresetMinIOUsesReviewedHostAndPortOnly() throws {
  var setup = S3Setup(.minio)
  #expect(setup.endpoint == nil && setup.port == "9000" && !setup.localHTTP)
  let invalid = [
    "", "https://nas.example", "abc:9000", "name/path", "user@server", "server.",
    "server test", "..", "127.0.0.256", "127.1", "127.00.0.1", "0", "-host",
    "host-", "bad..domain", "a." + String(repeating: "z", count: 64),
  ]
  for host in invalid {
    setup.server = host
    #expect(setup.endpoint == nil, "\(host)")
  }
  setup.server = "s3.intranet.test"
  setup.region = "lab-01"
  for invalid in ["", "0", "2.0", "09000", "+443", "65536", "9000 ", "-1", "９０００"] {
    setup.port = invalid
    #expect(setup.endpoint == nil, "\(invalid)")
  }
  setup.port = "9443"
  #expect(!setup.offersLocalHTTP)
  setup.localHTTP = true
  #expect(setup.endpoint == nil)
  setup.localHTTP = false
  let server = try #require(setup.endpoint)
  var draft = s3Draft()
  draft.awsSession = AWSSession()
  try draft.applyS3Endpoint(server)
  expectReset(draft)
  #expect(
    try draft.profile.url("") == "https://s3.intranet.test:9443/bucket-name/Caf%C3%A9%20%2B%20teste"
  )
  #expect(S3Setup(matching: draft.profile) == nil)
  #expect(S3Setup(selecting: .minio, for: draft.profile) == setup)
  #expect(S3Setup(editing: draft.profile) == setup)
  draft.profile.user = "new-key"
  draft.secret = "new-secret"
  try draft.profile.validate()
  try draft.applyS3Endpoint(server)
  #expect(draft.secret == "new-secret")
  setup.port = "443"
  try draft.applyS3Endpoint(#require(setup.endpoint))
  expectReset(draft)
  #expect(try draft.profile.url("").hasPrefix("https://s3.intranet.test/"))
  draft.useAWSCLI(true)
  #expect(throws: Failure.self) { try draft.applyS3Endpoint(server) }
  #expect(draft.profile.awsProfile == "default" && draft.profile.host.isEmpty)
}

@Test func s3PresetMinIOLocalHTTPRequiresExplicitSelection() throws {
  var draft = s3Draft()
  var setup = S3Setup(.minio)
  for host in ["127.0.0.1", "localhost"] {
    setup.server = host
    #expect(setup.offersLocalHTTP && !setup.localHTTP)
    try draft.applyS3Endpoint(#require(setup.endpoint))
    #expect(try draft.profile.url("").hasPrefix("https://\(host):9000/"))
    draft.profile.user = "local"
    draft.secret = "obsolete"
    setup.localHTTP = true
    try draft.applyS3Endpoint(#require(setup.endpoint))
    expectReset(draft)
    #expect(try draft.profile.url("").hasPrefix("http://\(host):9000/"))
    #expect(S3Setup(selecting: .minio, for: draft.profile) == setup)
    setup.port = "9001"
    #expect(!setup.localHTTP)
    setup.port = "9000"
    setup.localHTTP = true
  }
  setup.server = "localhost.example"
  #expect(!setup.localHTTP && !setup.offersLocalHTTP)
  setup.region = "lab/01"
  #expect(setup.endpoint == nil)
  setup.region = "us-east-1"
  try draft.applyS3Endpoint(#require(setup.endpoint))
  #expect(!draft.profile.allowPlain)
  #expect(try draft.profile.url("").hasPrefix("https://localhost.example:9000/"))
}
