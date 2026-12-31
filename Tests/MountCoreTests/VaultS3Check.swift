import Foundation
import Testing

@testable import MountCore

struct S3VaultCheckTests {
  let name = "Mountly-24359ed8-22fd-4365-97f6-d716417feabc"

  @Test func copiedLocationIsExactAndNeverSelectsAnotherMount() throws {
    var profile = Profile()
    profile.kind = .s3
    profile.readOnly = true
    profile.bucket = "test-bucket"
    for root in ["", "/", "Archive", "/Café/Space %40/", "a/b/c"] {
      profile.root = root
      let address = profile.vaultAddress(name)
      let base = (["test-bucket"] + root.remoteParts + [name]).joined(separator: "/")
      #expect(address == "s3://" + base + "/")
      for input in [name, name + "/", address, " " + address + "\n", "s3://" + base] {
        #expect(try profile.vaultPrefix(input) == name)
      }
      for bad in [
        "", "Mountly-", "Mountly-" + String(repeating: "a", count: 36),
        name.uppercased(), name.lowercased(), name + "//", address + "/", address + "extra",
        "../" + name, "s3:///other/" + name, base, name + "?x", address + "#", "/" + name,
        address.replacingOccurrences(of: "test-bucket", with: "test-bucket/../test-bucket"),
        address.replacingOccurrences(of: "test-bucket", with: "other-bucket"),
        "s3://test-bucket/%2F/" + name, "https://example.org/" + name,
      ] {
        #expect(throws: Failure.self) { try profile.vaultPrefix(bad) }
      }
    }
    profile.root = "Café"
    let location = profile.vaultAddress(name)
    #expect(throws: Failure.self) {
      try profile.vaultPrefix(location.decomposedStringWithCanonicalMapping)
    }
    profile.root = "another"
    #expect(throws: Failure.self) { try profile.vaultPrefix(location) }
    profile.readOnly = false
    #expect(try profile.vaultPrefix(name) == name)
    profile.localEdits = true
    #expect(throws: Failure.self) { try profile.vaultPrefix(name) }
    profile.localEdits = false
    for other in Provider.allCases where other != .s3 {
      profile.kind = other
      #expect(throws: Failure.self) { try profile.vaultPrefix(name) }
    }
  }

  @Test func encoderRejectsNoncanonicalEntriesBeforeTheyCanBecomeProof() throws {
    let a = String(repeating: "a", count: 26)
    let b = String(repeating: "b", count: 26)
    let hash = Data(repeating: 42, count: 32)
    var inventory = VaultReference.Inventory()
    #expect(throws: Failure.self) { try inventory.reference() }
    for name in [a + "//" + b, "file", a + "/", "/", a.uppercased(), ""] {
      #expect(throws: Failure.self) { try inventory.append(name) }
    }
    try inventory.append(a)
    #expect(throws: Failure.self) { try inventory.append(a) }
    #expect(throws: Failure.self) { try inventory.append(b, file: (0, hash)) }
    #expect(throws: Failure.self) { try inventory.append(b, file: (1, Data())) }
    try inventory.append(b, file: (32, hash))
    #expect(throws: Failure.self) { try inventory.append(a, file: (32, hash)) }
    #expect(try inventory.reference().text.count == 68)
  }
}
