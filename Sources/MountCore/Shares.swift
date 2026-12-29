import Foundation
import NetFS

extension Profile {
  package func shareURL() throws -> URL {
    try validate()
    guard kind.native else { throw Failure(L("Protocolo incompatível.")) }
    let path = try pathParts(root).map(escape).joined(separator: "/")
    let scheme = kind == .smb ? "smb" : "nfs"
    let authority = endpoint + (port == kind.port ? "" : ":\(port)")
    // The macOS NFS plug-in parses the authority port but builds the
    // mount_nfs arguments from the options query. Only numeric, validated
    // settings enter it. Keep the server's default discovery otherwise.
    var query = ""
    if kind == .nfs, port != kind.port || nfsMountPort != nil {
      query = "?options=port:\(port)"
      if let nfsMountPort { query += ",mountport:\(nfsMountPort),vers:3,tcp" }
    }
    guard let url = URL(string: "\(scheme)://\(authority)/\(path)\(query)") else {
      throw Failure(L("Endereço inválido."))
    }
    return url
  }
}

extension Mount {
  /// NetAuth handles authentication. Never supply a password in a URL or process argument.
  @concurrent package static func attachShare(_ profile: Profile, interactive: Bool) async throws
    -> URL
  {
    try await attachShare(profile, interactive: interactive, at: nil)
  }

  @concurrent static func attachShare(
    _ profile: Profile, interactive: Bool, at directory: URL?
  ) async throws -> URL {
    let url = try profile.shareURL()
    let flags =
      Int(MNT_NOSUID) | Int(MNT_NODEV) | Int(MNT_NOEXEC) | (profile.readOnly ? Int(MNT_RDONLY) : 0)
    let session = NSMutableDictionary(dictionary: ["UIOption": interactive ? "AllowUI" : "NoUI"])
    let options = NSMutableDictionary(dictionary: ["MountFlags": flags])
    let guest = profile.kind == .smb && profile.smbGuest == true
    if guest {
      // A guest-only profile must not reuse a named user's session.
      session["Guest"] = true
      session["ForceNewSession"] = true
      session["NoUserPreferences"] = true
      session["UIOption"] = "NoUI"
    }
    if (profile.kind == .nfs || guest) && profile.endpoint == "127.0.0.1" {
      session["AllowLoopback"] = true
    }
    if directory != nil {
      session["ForceNewSession"] = true
      options["MountAtMountDir"] = true
      options["MountFlags"] = flags | Int(MNT_DONTBROWSE)
    }
    var points: Unmanaged<CFArray>?
    try Task.checkCancellation()
    let status = NetFSMountURLSync(
      url as CFURL, directory as CFURL?, nil, nil, session as CFMutableDictionary,
      options as CFMutableDictionary,
      &points)
    let paths = points?.takeRetainedValue() as? [String]
    guard status == 0, let paths, paths.count == 1, let path = paths.first, path.hasPrefix("/"),
      path != "/"
    else {
      throw Failure(String(format: L("O macOS não montou o compartilhamento (%d)."), status))
    }
    let mounted = URL(fileURLWithPath: path, isDirectory: true)
    if let directory, directory.standardizedFileURL.path != mounted.standardizedFileURL.path {
      // The server may already be open in Finder. Do not adopt or
      // unmount a path that was not allocated for this private read.
      throw Failure(L("O Mac não abriu uma montagem separada para conferência."))
    }
    if profile.readOnly
      && (try? mounted.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) != true
    {
      try await detach(mounted)
      throw Failure(L("O servidor não confirmou o modo somente leitura."))
    }
    return mounted
  }
}
