import Foundation

/// A preset produces the same fields as the manual editor. Saved profiles
/// never depend on a future version of this list or on a provider dropdown.
package struct S3Setup: Equatable, Sendable {
  package enum Service: String, CaseIterable, Sendable {
    case aws = "Amazon S3"
    case r2 = "Cloudflare R2"
    case b2 = "Backblaze B2"
    case wasabi = "Wasabi"

    package var regions: [String] {
      switch self {
      case .aws:
        ["us-east-1", "sa-east-1", "us-west-2", "eu-west-1", "eu-central-1", "ap-southeast-1"]
      case .r2: ["auto"]
      case .b2: ["us-east-005", "us-west-004", "eu-central-003"]
      case .wasabi: ["us-east-1", "us-west-1", "eu-central-1", "eu-west-1", "ap-northeast-1"]
      }
    }
  }
  package enum Jurisdiction: String, CaseIterable, Sendable {
    case global = ""
    case eu = ".eu"
    case fedramp = ".fedramp"
  }
  package struct Endpoint: Equatable, Sendable {
    fileprivate let service: Service
    fileprivate let host: String
    package let region: String
    package var server: String { host.isEmpty ? Profile.amazonEndpoint(region) : host }

    package func changes(_ profile: Profile) -> Bool {
      profile.endpoint != server || profile.port != 443 || profile.allowPlain
        || profile.region != region
    }
  }

  package let service: Service
  package var region: String
  package var accountID = ""
  package var jurisdiction = Jurisdiction.global

  package init(_ service: Service) {
    self.service = service
    region = service.regions[0]
  }

  /// Only prefill an exact round trip. A custom endpoint remains manual.
  package init?(matching profile: Profile) {
    guard profile.kind == .s3, profile.port == 443, !profile.allowPlain else { return nil }
    for service in Service.allCases {
      var candidate = Self(service)
      candidate.region = profile.region
      if service == .r2 {
        guard let dot = profile.host.firstIndex(of: "."), profile.region == "auto" else { continue }
        candidate.accountID = String(profile.host[..<dot])
        guard
          let location = Jurisdiction.allCases.first(where: {
            profile.host[dot...] == $0.rawValue + ".r2.cloudflarestorage.com"
          })
        else { continue }
        candidate.jurisdiction = location
      }
      if candidate.endpoint?.host == profile.host {
        self = candidate
        return
      }
    }
    return nil
  }

  package var endpoint: Endpoint? {
    if service == .r2 {
      guard accountID.wholeMatch(of: /[0-9a-fA-F]{32}/) != nil else { return nil }
      return Endpoint(
        service: service,
        host: accountID.lowercased() + jurisdiction.rawValue + ".r2.cloudflarestorage.com",
        region: "auto")
    }
    guard region.utf8.count <= 63,
      region.wholeMatch(of: /[a-z]{2}(?:-[a-z0-9]+)+-[0-9]+/) != nil
    else { return nil }
    let host: String
    switch service {
    case .aws:
      guard !region.hasPrefix("cn-"), !region.hasPrefix("us-iso"), !region.hasPrefix("eu-iso")
      else { return nil }
      host = ""
    case .b2: host = "s3.\(region).backblazeb2.com"
    case .wasabi: host = "s3.\(region).wasabisys.com"
    case .r2: return nil
    }
    return Endpoint(service: service, host: host, region: region)
  }
}

extension Profile {
  static func amazonEndpoint(_ region: String) -> String { "s3.\(region).amazonaws.com" }
}

extension Account {
  /// Update credentials in the same mutation as the host field. A delayed
  /// onChange is too late if the user tests, saves or leaves the form.
  package mutating func editServer(_ update: (inout Profile) -> Void) {
    let previous = profile
    update(&profile)
    let s3 = profile.kind == .s3
    guard
      previous.kind != profile.kind || previous.endpoint != profile.endpoint
        || previous.port != profile.port
        || (s3 && (previous.region != profile.region || previous.allowPlain != profile.allowPlain))
    else { return }
    clearServerCredentials()
    if s3, profile.awsProfile != nil { profile.awsProfile = "" }
  }

  package mutating func applyS3Endpoint(_ endpoint: S3Setup.Endpoint) throws {
    guard profile.kind == .s3, profile.awsProfile == nil || endpoint.service == .aws else {
      throw Failure(L("Protocolo incompatível."))
    }
    editServer {
      $0.host = endpoint.host
      $0.region = endpoint.region
      $0.port = 443
      $0.allowPlain = false
    }
  }

  package mutating func useAWSCLI(_ enabled: Bool) {
    guard profile.kind == .s3, enabled != (profile.awsProfile != nil) else { return }
    if enabled {
      if !profile.host.isEmpty { profile.region = S3Setup(.aws).region }
      profile.host = ""
      profile.port = 443
      profile.allowPlain = false
    }
    profile.awsProfile = enabled ? "default" : nil
    clearServerCredentials()
  }

  private mutating func clearServerCredentials() {
    secret = ""
    token = ""
    profile.key = ""
    awsSession = nil
    guard profile.kind == .s3 else { return }
    profile.user = ""
    profile.readOnly = true
    profile.auto = false
    profile.autoUpload = nil
    profile.localEdits = nil
    profile.s3Class = nil
    profile.changeClassOnReplacement = nil
  }
}
