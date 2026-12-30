import Foundation

/// A preset produces the same fields as the manual editor. Saved profiles
/// never depend on a future version of this list or on a provider dropdown.
package struct S3Setup: Equatable, Sendable {
  package enum Service: String, CaseIterable, Sendable {
    case aws = "Amazon S3"
    case r2 = "Cloudflare R2"
    case b2 = "Backblaze B2"
    case wasabi = "Wasabi"
    case minio = "MinIO"

    package var regions: [String] {
      switch self {
      case .aws:
        ["us-east-1", "sa-east-1", "us-west-2", "eu-west-1", "eu-central-1", "ap-southeast-1"]
      case .r2: ["auto"]
      case .minio: ["us-east-1"]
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
    package let port: Int
    package let allowPlain: Bool

    fileprivate init(
      service: Service, host: String, region: String, port: Int = 443, allowPlain: Bool = false
    ) {
      self.service = service
      self.host = host
      self.region = region
      self.port = port
      self.allowPlain = allowPlain
    }
    package var server: String { host.isEmpty ? Profile.amazonEndpoint(region) : host }

    package func changes(_ profile: Profile) -> Bool {
      profile.endpoint != server || profile.port != port || profile.allowPlain != allowPlain
        || profile.region != region
    }
  }

  package let service: Service
  package var region: String
  package var accountID = ""
  package var jurisdiction = Jurisdiction.global

  package var server = "" {
    didSet { if oldValue != server { localHTTP = false } }
  }
  package var port = "9000" {
    didSet { if oldValue != port { localHTTP = false } }
  }
  package var localHTTP = false
  package var offersLocalHTTP: Bool { service == .minio && Profile.localHTTPHost(server) }

  package init(_ service: Service) {
    self.service = service
    region = service.regions[0]
  }

  /// Keep a manual host in the custom form instead of suggesting another provider.
  package init(editing profile: Profile) {
    if let saved = Self(matching: profile) {
      self = saved
    } else if profile.kind == .s3, profile.awsProfile == nil, !profile.host.isEmpty {
      self.init(selecting: .minio, for: profile)
    } else {
      self.init(.aws)
      if !profile.region.isEmpty { region = profile.region }
    }
  }

  /// Custom S3 hosts do not identify a vendor. Never prefill another
  /// provider's server when switching from a known preset.
  package init(selecting service: Service, for profile: Profile) {
    if let saved = S3Setup(matching: profile) {
      self = saved.service == service ? saved : Self(service)
    } else {
      self.init(service)
      if service == .minio, profile.kind == .s3, profile.awsProfile == nil, !profile.host.isEmpty {
        server = profile.host
        port = String(profile.port)
        region = profile.region
        localHTTP = offersLocalHTTP && profile.allowPlain
      }
    }
  }

  /// Only prefill an exact round trip. A custom endpoint remains manual.
  package init?(matching profile: Profile) {
    guard profile.kind == .s3, profile.port == 443, !profile.allowPlain else { return nil }
    for service in Service.allCases where service != .minio {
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

  private static func validAddress(_ host: String) -> Bool {
    guard (1...253).contains(host.utf8.count),
      host.wholeMatch(of: /[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*/) != nil
    else { return false }
    let labels = host.split(separator: ".")
    if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
      return labels.count == 4
        && labels.allSatisfy { value in
          guard let octet = UInt8(value) else { return false }
          return String(octet) == value
        }
    }
    return labels.allSatisfy { $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" }
  }

  package var endpoint: Endpoint? {
    if service == .minio {
      guard Self.validAddress(server), let number = Int(port), (1...65535).contains(number),
        String(number) == port, region.wholeMatch(of: /[a-zA-Z0-9-]{1,64}/) != nil,
        !localHTTP || offersLocalHTTP
      else { return nil }
      return Endpoint(
        service: service, host: server, region: region, port: number, allowPlain: localHTTP)
    }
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
    case .r2, .minio: return nil
    }
    return Endpoint(service: service, host: host, region: region)
  }
}

extension Profile {
  static func amazonEndpoint(_ region: String) -> String { "s3.\(region).amazonaws.com" }
}

extension Account {
  package mutating func applyS3Endpoint(_ endpoint: S3Setup.Endpoint) throws {
    guard profile.kind == .s3, profile.awsProfile == nil || endpoint.service == .aws else {
      throw Failure(L("Protocolo incompatível."))
    }
    editServer {
      $0.host = endpoint.host
      $0.region = endpoint.region
      $0.port = endpoint.port
      $0.allowPlain = endpoint.allowPlain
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
}
