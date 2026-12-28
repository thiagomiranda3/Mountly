import Foundation
import Synchronization
import Testing

@testable import MountCore

private func cliProfile() -> Profile {
  var p = Profile()
  p.name = "Testing"
  p.kind = .s3
  p.bucket = "mountly-test"
  p.user = "123456789012"
  p.awsProfile = "test-only"
  p.port = 443
  return p
}

@Test func profileBindingAndRedaction() throws {
  let p = cliProfile()
  try p.validate()
  var other = p
  other.awsProfile = "other"
  #expect(p.recoveryTarget("a") != other.recoveryTarget("a"))
  let template = String(decoding: try ConnectionTemplate(p).encoded(), as: UTF8.self)
  #expect(!template.contains("test-only") && !template.contains(p.user))
  for invalid in ["", "--invalid", "../other", "name\n"] {
    other.awsProfile = invalid
    #expect(throws: Failure.self) { try other.validate() }
  }
  other = p
  other.host = "other.invalid"
  #expect(throws: Failure.self) { try other.validate() }
  other = p
  other.user = "invalid"
  #expect(throws: Failure.self) { try other.validate() }
}

@Test func awsSingleRenewalAndAccountChange() async throws {
  let p = cliProfile()
  let start = Date(timeIntervalSince1970: 0)
  let calls = Mutex(0)
  let session = AWSSession { arguments, env in
    let n = calls.withLock { count in count += 1; return count }
    if arguments.first == "configure" {
      #expect(arguments.contains("test-only"))
      #expect(env["AWS_ACCESS_KEY_ID"] == nil)
      let expiration: String
      switch n {
      case 1: expiration = "1970-01-01T00:05:00Z"
      case 5: expiration = "1970-01-01T00:15:00Z"
      default: expiration = "1970-01-01T00:10:00.000Z"
      }
      return try JSONSerialization.data(withJSONObject: [
        "Version": 1, "AccessKeyId": "fixture-\(n)", "SecretAccessKey": "demo",
        "SessionToken": "session", "Expiration": expiration,
      ])
    }
    #expect(arguments.first == "sts" && !arguments.contains("demo"))
    #expect(env["AWS_ACCESS_KEY_ID"] == "fixture-\(n - 1)")
    #expect(env["AWS_SESSION_TOKEN"] == "session")
    #expect(env["AWS_CONFIG_FILE"] == "/dev/null")
    let account = n <= 4 ? p.user : "000000000000"
    return try JSONSerialization.data(withJSONObject: ["Account": account])
  }
  #expect(try session.resolve(p, now: start).user == "fixture-1")
  try await withThrowingTaskGroup(of: String.self) { jobs in
    for _ in 0..<16 {
      jobs.addTask { try session.resolve(p, now: start.addingTimeInterval(220)).user }
    }
    for try await value in jobs { #expect(value == "fixture-3") }
  }
  #expect(calls.withLock { $0 } == 4)
  #expect(throws: Failure.self) {
    try session.resolve(p, now: start.addingTimeInterval(515))
  }
  #expect(calls.withLock { $0 } == 6)
  #expect(throws: Failure.self) {
    try session.resolve(p, now: start.addingTimeInterval(620))
  }
  #expect(calls.withLock { $0 } == 7)
  var account = Account(p)
  account.awsSession = session
  let data = try JSONEncoder().encode(account)
  #expect(!String(decoding: data, as: UTF8.self).contains("fixture-"))
  #expect(try JSONDecoder().decode(Account.self, from: data).awsSession == nil)
}
