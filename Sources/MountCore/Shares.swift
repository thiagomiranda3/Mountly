import Foundation
import NetFS

extension Profile {
  package func shareURL() throws -> URL {
    try validate()
    guard kind.native else { throw Failure(L("Protocolo incompatível.")) }
    let path = try pathParts(root).map(escape).joined(separator: "/")
    let scheme = kind == .smb ? "smb" : "nfs"
    let authority = endpoint + (port == kind.port ? "" : ":\(port)")
    guard let url = URL(string: "\(scheme)://\(authority)/\(path)") else {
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
    let url = try profile.shareURL()
    let flags =
      Int(MNT_NOSUID) | Int(MNT_NODEV) | Int(MNT_NOEXEC) | (profile.readOnly ? Int(MNT_RDONLY) : 0)
    let session = NSMutableDictionary(dictionary: ["UIOption": interactive ? "AllowUI" : "NoUI"])
    let options = NSMutableDictionary(dictionary: ["MountFlags": flags])
    var points: Unmanaged<CFArray>?
    let status = NetFSMountURLSync(
      url as CFURL, nil, nil, nil, session as CFMutableDictionary, options as CFMutableDictionary,
      &points)
    let paths = points?.takeRetainedValue() as? [String]
    guard status == 0, let paths, paths.count == 1, let path = paths.first, path.hasPrefix("/"),
      path != "/"
    else {
      throw Failure(String(format: L("O macOS não montou o compartilhamento (%d)."), status))
    }
    let mounted = URL(fileURLWithPath: path, isDirectory: true)
    if profile.readOnly
      && (try? mounted.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) != true
    {
      try await detach(mounted)
      throw Failure(L("O servidor não confirmou o modo somente leitura."))
    }
    return mounted
  }
}
