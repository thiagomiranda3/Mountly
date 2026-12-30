import Foundation

extension Profile {
  fileprivate func sameServer(as other: Profile) -> Bool {
    kind == other.kind && endpoint == other.endpoint && port == other.port
      && (kind != .s3 || (region == other.region && allowPlain == other.allowPlain))
  }

  /// Bind delayed secure-field edits to the destination and authentication
  /// method the user was looking at. Use exact bytes for paths and names.
  package func acceptsSecret(from other: Profile) -> Bool {
    sameServer(as: other) && id == other.id && user.utf8.elementsEqual(other.user.utf8)
      && awsProfile == other.awsProfile
      && (kind != .sftp
        || (key.utf8.elementsEqual(other.key.utf8)
          && known.utf8.elementsEqual(other.known.utf8)))
  }
}

extension Account {
  /// Invalidate the secret synchronously with the field change. In
  /// particular, a key passphrase must never become a login password.
  package mutating func editServer(_ update: (inout Profile) -> Void) {
    let previous = profile
    update(&profile)
    guard !profile.acceptsSecret(from: previous) else { return }
    if profile.sameServer(as: previous) {
      secret = ""
      token = ""
      awsSession = nil
    } else {
      clearServerCredentials()
      if profile.kind == .s3, profile.awsProfile != nil { profile.awsProfile = "" }
    }
  }

  mutating func clearServerCredentials() {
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
