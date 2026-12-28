import Foundation

extension Profile {
  // Keep old recovery bindings byte-identical for static credentials.
  var destinationUser: String {
    guard let awsProfile else { return user }
    return "aws-cli/" + user + "/" + awsProfile
  }
  func validateAWS() throws {
    guard let awsProfile else { return }
    guard kind == .s3, host.isEmpty, port == 443, !allowPlain,
      awsProfile.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.@+-]{0,127}/) != nil,
      user.wholeMatch(of: /[0-9]{12}/) != nil,
      region.wholeMatch(of: /[a-z]{2}-[a-z0-9-]+-[0-9]+/) != nil
    else {
      throw Failure(L("Informe um perfil da AWS CLI, a conta de 12 dígitos e a região da AWS."))
    }
  }
}

/// Shared by range, control and streaming connections for one mounted account.
/// Runs only on transport queues. No timers, disk cache or automatic write retry.
final class AWSSession: @unchecked Sendable {
  struct Keys: Sendable {
    let user, secret, token: String
    let expires: Date
  }
  typealias Invoke = @Sendable ([String], [String: String]) throws -> Data
  private let invoke: Invoke
  private let lock = NSLock()
  private var saved: (String, Keys)?
  init(invoke: @escaping Invoke = { arguments, environment in
    try Helper.run(Helper.installed("aws"), arguments, env: environment, limit: 32768, timeout: 25)
  }) { self.invoke = invoke }

  func rejected(_ keys: Keys) {
    lock.withLock {
      if saved?.1.user == keys.user && saved?.1.token == keys.token { saved = nil }
    }
  }

  private struct Export: Decodable {
    let Version: Int
    let AccessKeyId, SecretAccessKey: String
    let SessionToken, Expiration: String?
  }
  private struct Identity: Decodable { let Account: String }

  func resolve(_ profile: Profile, now: Date = Date()) throws -> Keys {
    try profile.validateAWS()
    guard let name = profile.awsProfile else { throw Failure(L("Operação indisponível.")) }
    let owner = profile.recoveryTarget("")
    return try lock.withLock {
      if let (id, keys) = saved, id == owner, keys.expires.timeIntervalSince(now) > 90 {
        return keys
      }
      saved = nil
      let error = Failure(L("Não foi possível validar a sessão da AWS. Confira o perfil e a conta."), 403)
      let env = ["AWS_EC2_METADATA_DISABLED": "true", "AWS_PAGER": "",
                 "AWS_CLI_AUTO_PROMPT": "off", "AWS_DEFAULT_REGION": profile.region]
      let data = try invoke(
        ["configure", "export-credentials", "--profile", name, "--format", "process"], env)
      guard let value = try? JSONDecoder().decode(Export.self, from: data),
        value.Version == 1, !value.AccessKeyId.isEmpty, !value.SecretAccessKey.isEmpty,
        [value.AccessKeyId, value.SecretAccessKey, value.SessionToken ?? ""].allSatisfy({
          $0.utf8.count <= 16384 && $0.rangeOfCharacter(from: .controlCharacters) == nil
        })
      else { throw error }
      let expires: Date
      if let expiration = value.Expiration {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = ISO8601DateFormatter().date(from: expiration) ?? fractional.date(from: expiration),
          date.timeIntervalSince(now) > 90
        else { throw error }
        expires = date
      } else {
        // Static credentials are also refreshed on use, in case the profile rotated.
        expires = now.addingTimeInterval(900)
      }
      var isolated = env
      isolated["AWS_CONFIG_FILE"] = "/dev/null"
      isolated["AWS_SHARED_CREDENTIALS_FILE"] = "/dev/null"
      isolated["AWS_ACCESS_KEY_ID"] = value.AccessKeyId
      isolated["AWS_SECRET_ACCESS_KEY"] = value.SecretAccessKey
      isolated["AWS_SESSION_TOKEN"] = value.SessionToken
      let sts = "https://sts." + profile.region + ".amazonaws.com"
      let identity = try invoke(
        ["sts", "get-caller-identity", "--output", "json", "--endpoint-url", sts], isolated)
      guard let caller = try? JSONDecoder().decode(Identity.self, from: identity),
        caller.Account == profile.user
      else { throw error }
      let keys = Keys(user: value.AccessKeyId, secret: value.SecretAccessKey,
                      token: value.SessionToken ?? "", expires: expires)
      saved = (owner, keys)
      return keys
    }
  }
}
