import Foundation
import Security

package enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
  case sftp = "SFTP"
  case s3 = "S3"
  case ftps = "FTPS"
  case implicitFTPS = "FTPS-Implicit"
  case ftp = "FTP"
  case dav = "WebDAV"
  case smb = "SMB"
  case nfs = "NFS"
  case drive = "Google Drive"
  case dropbox = "Dropbox"
  case onedrive = "OneDrive"
  case crypt = "rclone crypt"
  case demo = "Demonstração"
  package var id: Self { self }
  package var native: Bool { self == .smb || self == .nfs }
  package var cloud: Bool { rcloneType != nil }
  // Crypt is restricted to the read-only disk image. A native network
  // read may use local temporary storage to stage a verified suffix.
  var cloudNetworkReader: Bool { self == .drive || self == .onedrive || self == .dropbox }
  var rcloneType: String? {
    switch self {
    case .drive: "drive"
    case .dropbox: "dropbox"
    case .onedrive: "onedrive"
    case .crypt: "crypt"
    default: nil
    }
  }
  package var web: Bool { self == .s3 || self == .dav }
  package var protectedFTP: Bool { self == .ftps || self == .implicitFTPS }
  package var usesFTP: Bool { self == .ftp || protectedFTP }
  package var supportsLargeCatalog: Bool { web || usesRename }
  package var usesRename: Bool { self == .sftp || usesFTP }
  package var usesUnixListing: Bool { self == .sftp || usesFTP }

  private static let serverZones = Set(TimeZone.knownTimeZoneIdentifiers).union(["UTC"])

  func checkedListingZone(_ id: String?) throws -> TimeZone? {
    guard let id else { return nil }
    guard usesUnixListing, id.utf8.count <= 128, Self.serverZones.contains(id),
      let zone = TimeZone(identifier: id)
    else { throw Failure(L("Revise o fuso horário do servidor.")) }
    return zone
  }

  package var writable: Bool { web || usesRename || native }
  package var port: Int {
    switch self {
    case .smb: 445
    case .nfs: 2049
    case .sftp: 22
    case .ftps, .ftp: 21
    case .implicitFTPS: 990
    default: 443
    }
  }
}
package struct Failure: LocalizedError, Sendable {
  package let message: String
  package let status: Int
  enum Interruption: Sendable { case transport, incompleteFTPList }
  let interruption: Interruption?
  var interrupted: Bool { interruption != nil }
  // A failed identity check can be explained before the recycle
  // starts. A late HTTP 412 by itself never proves that nothing moved.
  private(set) var requiresFinderReview = false
  init(finderReview message: String) {
    self.init(message, 412)
    requiresFinderReview = true
  }
  // A native LOCK may be a preview. Only this early, non-mutating
  // refusal can be reported without claiming an upload failed.
  private(set) var incompleteFinderRead = false
  init(incompleteFinderRead message: String) {
    self.init(message, 412)
    incompleteFinderRead = true
  }
  // Some compatible services version regular objects but not folder
  // markers. Only a missing version before DELETE has this meaning.
  private(set) var missingMarkerVersion = false
  init(unversionedS3Marker message: String) {
    self.init(message, 409)
    missingMarkerVersion = true
  }
  // Only a lock reported before starting a DAV mutation permits the
  // journal to call this a paused edit. A late HTTP 423 is ambiguous.
  private(set) var lockedBeforeWriting = false
  init(lockedBeforeWriting message: String) {
    self.init(message, 423)
    lockedBeforeWriting = true
  }
  package var errorDescription: String? { message }
  init(incompleteFTPList message: String) {
    self.message = message
    status = 502
    interruption = .incompleteFTPList
  }
  package init(_ message: String, _ status: Int = 500, interrupted: Bool = false) {
    self.interruption = interrupted ? .transport : nil
    self.message = message
    self.status = status
  }
}
private let unreserved = CharacterSet(
  charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")

package func escape(_ value: String) -> String {
  value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
}
package enum EditCapacity: Int, Codable, CaseIterable, Sendable {
  case standard = 32
  case large = 64
  case extraLarge = 128
  var bytes: Int { rawValue << 30 }

  // Extended disks require room for both new edits and a complete recovery copy.
  // Only the initial layout uses this policy. Never resize a saved sector map.
  func check(available: Int64?, originals: Int64) throws {
    guard self != .standard else { return }
    guard let available, originals >= 0, available >= originals else {
      throw Failure(L("Espaço insuficiente no Mac."), 507)
    }
    try EditSession.requireFreeSpace(
      available - originals, incoming: Int64(bytes), backup: Int64(bytes))
  }
}

package struct Profile: Identifiable, Codable, Sendable, Equatable {
  package var id = UUID()
  // Binds the menu entry to the corresponding save in the Keychain.
  // Not part of a remote identity, cache key or connection template.
  package var catalogRevision: UUID?
  var browserLogin: Bool?
  package var name = "", host = "", root = "", user = "", region = "us-east-1", bucket = "",
    key = "", known = ""
  package var kind: Provider = .sftp
  package var port = 22
  package var nfsMountPort: Int?
  package var smbGuest: Bool?
  // Both FTP LIST and the SFTP v3 long name can omit the time zone.
  // An old profile follows the Mac, just as before.
  package var listingTimeZone: String?

  func listingClock(now: Date = .now) throws -> Listing.UnixClock {
    try Listing.UnixClock(now: now, timeZone: kind.checkedListingZone(listingTimeZone) ?? .current)
  }

  package var auto = false, allowPlain = false
  package var readOnly = true {
    didSet { if readOnly { ftpWriterTarget = nil } }
  }
  // RNTO can silently replace a file created after our final LIST.
  // Remember a user's single-writer declaration for this destination only.
  private var ftpWriterTarget: String?
  package var exclusiveFTPWriter: Bool {
    get {
      kind.usesFTP && !readOnly && ftpWriterTarget != nil
        && ftpWriterTarget == recoveryTarget("")
    }
    set {
      ftpWriterTarget = newValue && kind.usesFTP && !readOnly ? recoveryTarget("") : nil
    }
  }
  package var needsFTPConfirmation: Bool { kind.usesFTP && !readOnly && !exclusiveFTPWriter }
  package func requireFTPConfirmation() throws {
    if needsFTPConfirmation {
      throw Failure(
        L(
          "Para gravar por FTP ou FTPS, confirme que só o Mountly neste Mac grava nesta pasta ou ative Somente leitura."
        ), 403)
    }
  }
  package var awsProfile: String?
  package var s3Class: S3StorageClass?
  package var changeClassOnReplacement: Bool?
  package var localDisk: Bool?
  package var largeCatalog: Bool?
  package var groupLargeFolders: Bool?
  package var usesLargeCatalog: Bool {
    kind.supportsLargeCatalog && readOnly && localDisk == true && largeCatalog == true
  }
  package var hideLocalDisk: Bool?
  // Keep each presentation separate. A previously hidden disk must not
  // make an existing network mount disappear on upgrade.
  package var hideNetworkVolume: Bool?
  package var hiddenInFinder: Bool {
    get {
      guard !kind.native else { return false }
      return (usesLocalDisk ? hideLocalDisk : hideNetworkVolume) == true
    }
    set {
      guard !kind.native else { return }
      if usesLocalDisk {
        hideLocalDisk = newValue
      } else {
        hideNetworkVolume = newValue ? true : nil
      }
    }
  }
  package var localEdits: Bool?
  package var editCapacity: EditCapacity?
  package var autoUpload: Bool?
  package var protectFinderDeletes: Bool?
  package var keepDrafts: Bool?
  package var historyOnly: Bool { writableDisk && autoUpload != true && keepDrafts == true }
  // The editor and legacy menu summaries show the requested mode.
  // Actual writes additionally require authorization for the exact target.
  package var requestsWriteAccess: Bool { kind.writable && !readOnly }
  package var requestsEditingDisk: Bool { requestsWriteAccess && !kind.native && localEdits == true }
  package var writableDisk: Bool { requestsEditingDisk && !needsFTPConfirmation }
  package var usesLocalDisk: Bool {
    kind == .crypt || requestsEditingDisk || (localDisk == true && !kind.native && !requestsWriteAccess)
  }
  package var networkRule: MountNetwork?
  package var wifi: String?
  package var wifiRequired: Bool { auto && !(wifi ?? "").isEmpty }
  package func matchesWiFi(_ current: String?) -> Bool {
    guard wifiRequired, let wifi, let current else { return false }
    return wifi.utf8.elementsEqual(current.utf8)
  }
  package var bandwidth = 0, ttl = 0
  package var volumeMemory: VolumeMemory?
  package var saveBattery: Bool?
  package var recordActivity: Bool?
  package init() {}
  package var knownFile: String {
    Self.sshPath(known.isEmpty ? "~/.ssh/known_hosts" : known)
  }
  var privateKeyFile: String { Self.sshPath(key) }

  private static func sshPath(_ value: String) -> String {
    if value.hasPrefix("~/") {
      return FileManager.default.homeDirectoryForCurrentUser.path + value.dropFirst()
    }
    return value
  }

  private static func readableSSHFile(_ path: String) -> Bool {
    var info = stat()
    return !path.utf8.contains(0) && stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
      && access(path, R_OK) == 0
  }
  package var title: String { kind == .s3 ? "S3 · " + bucket : kind.label }
  package var canWrite: Bool { requestsWriteAccess && !needsFTPConfirmation }
  /// rclone treats the name before ":" as part of the remote address.
  /// Do not silently normalize the spelling or let a name become a flag.
  static func isRemoteName(_ name: String) -> Bool {
    guard (1...128).contains(name.utf8.count), name.last != " ",
      name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
    else {
      return false
    }
    for (index, scalar) in name.unicodeScalars.enumerated() {
      switch scalar.properties.generalCategory {
      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
        .decimalNumber:
        continue
      default:
        guard index > 0, scalar == " " || scalar == "." || scalar == "_" || scalar == "-" else {
          return false
        }
      }
    }
    return true
  }

  package var endpoint: String { kind == .s3 && host.isEmpty ? Self.amazonEndpoint(region) : host }
  package static func validName(_ name: String) -> Bool {
    validComponent(name) && !name.hasPrefix(".") && !name.contains(":")
      && name == name.trimmingCharacters(in: .whitespacesAndNewlines) && name.utf8.count <= 100
  }
  package func validate() throws {
    try validateAWS()
    try validateLoginTarget()
    _ = try kind.checkedListingZone(listingTimeZone)
    guard Self.validName(name)
    else { throw Failure(L("Informe um nome de volume válido.")) }
    if networkRule == .ethernet && !(wifi ?? "").isEmpty {
      throw Failure(L("Remova o nome da rede Wi-Fi antes de selecionar Ethernet."))
    }
    if let wifi, wifi.utf8.count > 32 || wifi.rangeOfCharacter(from: .controlCharacters) != nil {
      throw Failure(L("Revise o nome da rede Wi-Fi."))
    }
    if smbGuest == true && kind != .smb { throw Failure(L("Protocolo incompatível.")) }
    if let nfsMountPort, kind != .nfs || !(1...65535).contains(nfsMountPort) {
      throw Failure(L("A porta de montagem NFSv3 deve estar entre 1 e 65535."))
    }
    if kind == .demo { return }
    guard (0...86400).contains(ttl), (0...10_485_760).contains(bandwidth) else {
      throw Failure(L("Revise os limites de cache e transferência."))
    }
    guard root.utf8.count <= 4096, !user.utf8.contains(0) else {
      throw Failure(L("Revise o usuário e o caminho."))
    }
    if kind == .crypt {
      guard readOnly, localEdits != true, autoUpload != true, keepDrafts != true,
        recordActivity != true
      else { throw Failure(L("Somente leitura."), 403) }
    }
    if kind.cloud {
      _ = try pathParts(root)
      guard Self.isRemoteName(host) else {
        throw Failure(L("Informe o nome do remoto do rclone, sem dois-pontos."))
      }
      return
    }
    guard (1...65535).contains(port),
      endpoint.wholeMatch(of: /[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*/) != nil
    else { throw Failure(L("Informe o host sem protocolo e uma porta válida.")) }
    let parts = try pathParts(root)
    if kind.native {
      guard kind == .smb ? parts.count == 1 : (!parts.isEmpty || root == "/") else {
        throw Failure(L("Informe o compartilhamento SMB ou o caminho exportado por NFS."))
      }
      return
    }
    if kind == .s3 {
      guard bucket.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]{1,61}[A-Za-z0-9]/) != nil,
        region.wholeMatch(of: /[a-zA-Z0-9-]{1,64}/) != nil
      else { throw Failure(L("Revise o bucket e a região.")) }
    }
    if kind == .ftp && !allowPlain { throw Failure(L("Confirme o uso de FTP sem criptografia.")) }
    try requireFTPConfirmation()
    if user.isEmpty && kind != .dav { throw Failure(L("Informe o usuário ou a chave de acesso.")) }
    if kind == .sftp {
      guard Self.readableSSHFile(knownFile) else {
        throw Failure(L("Informe um arquivo known_hosts com a identidade verificada do servidor."))
      }
      if !key.isEmpty && !Self.readableSSHFile(privateKeyFile) {
        throw Failure(L("Não foi possível ler a chave privada."))
      }
    }
  }
  func path(_ relative: String) throws -> String {
    let parts = try pathParts(root) + pathParts(relative)
    return parts.joined(separator: "/")
  }
  package static func localHTTPHost(_ host: String) -> Bool {
    host == "127.0.0.1" || host == "localhost"
  }
  func url(_ relative: String, directory: Bool = false) throws -> String {
    let scheme =
      kind.web
      ? ((allowPlain && Self.localHTTPHost(endpoint)) ? "http" : "https")
      : (kind == .sftp ? "sftp" : (kind == .implicitFTPS ? "ftps" : "ftp"))
    var parts = try pathParts(path(relative))
    if kind == .s3 { parts.insert(bucket, at: 0) }
    var url =
      "\(scheme)://\(endpoint)" + (port == kind.port && scheme != "http" ? "" : ":\(port)") + "/"
    if kind.usesFTP { url += "/" }
    url += parts.map(escape).joined(separator: "/")
    if directory && !url.hasSuffix("/") { url += "/" }
    return url
  }
}

package enum Vault {
  private static func query(_ id: UUID) -> [String: Any] {
    var fields: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "io.github.thiagomiranda3.mountly",
      kSecAttrAccount as String: id.uuidString,
    ]
    if let group = Bundle.main.object(forInfoDictionaryKey: "MountlyKeychainGroup") as? String {
      fields[kSecAttrAccessGroup as String] = group
      fields[kSecUseDataProtectionKeychain as String] = true
    }
    return fields
  }
  private static func failure(_ code: OSStatus) -> Failure {
    Failure(String(format: L("Acesso às Chaves do Mac recusado (%d)."), code))
  }
  static func check(_ code: OSStatus) throws {
    if code != errSecSuccess { throw failure(code) }
  }
  package static func save(_ data: Data, id: UUID) throws {
    var q = query(id)
    let values = [kSecValueData as String: data]
    let code = SecItemUpdate(q as CFDictionary, values as CFDictionary)
    if code == errSecItemNotFound {
      q[kSecValueData as String] = data
      q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      try check(SecItemAdd(q as CFDictionary, nil))
    } else {
      try check(code)
    }
  }
  package static func load(_ id: UUID) throws -> Data {
    guard let data = try loadIfPresent(id) else {
      throw failure(errSecItemNotFound)
    }
    return data
  }
  static func loadIfPresent(_ id: UUID) throws -> Data? {
    var q = query(id)
    q[kSecReturnData as String] = true
    var item: CFTypeRef?
    let code = SecItemCopyMatching(q as CFDictionary, &item)
    if code == errSecItemNotFound { return nil }
    try check(code)
    guard let data = item as? Data else { throw Failure(L("Credenciais indisponíveis.")) }
    return data
  }
  package static func remove(_ id: UUID) throws {
    let code = SecItemDelete(query(id) as CFDictionary)
    if code != errSecItemNotFound { try check(code) }
  }
}
package struct Account: Codable, Sendable {
  package var profile: Profile
  package var secret: String
  package var token: String
  var awsSession: AWSSession?
  var cloudAccess: CloudAccess?
  var dropboxAccess: DropboxAccess?
  var usesDropboxAPI: Bool {
    dropboxAccess != nil || (profile.kind == .dropbox && profile.browserLogin == true)
  }
  var requiredIdentity: CloudIdentity?
  #if DEBUG
    // Explicit injection keeps interoperability fixtures out of the user's rclone config.
    var fixtureRemote: Rclone?
    var fixtureSession: (@Sendable (String, Int64) throws -> AWSSession.Keys)?
  #endif
  private enum CodingKeys: String, CodingKey {
    case profile, secret, token, cloudAccess, dropboxAccess
  }
  package init(_ profile: Profile, secret: String = "", token: String = "") {
    self.profile = profile
    self.secret = secret
    self.token = token
  }
  package func save() throws {
    try saveCredentials { try Vault.save($0, id: $1) }
  }

  func saveCredentials(_ write: (Data, UUID) throws -> Void) throws {
    try profile.requireFTPConfirmation()
    var account = self
    if profile.awsProfile != nil {
      account.secret = ""
      account.token = ""
    }
    let config = try account.checkedConfiguration()
    try config?.validateForSave()
    try write(JSONEncoder().encode(account), profile.id)
    config?.didSave()
  }
  package static func load(_ id: UUID) throws -> Self {
    try JSONDecoder().decode(Self.self, from: Vault.load(id))
  }
  package static func savedProfile(_ id: UUID) throws -> Profile? {
    guard let data = try Vault.loadIfPresent(id) else { return nil }
    return try JSONDecoder().decode(Self.self, from: data).profile
  }
}
package struct Entry: Sendable, Equatable, Codable {
  package let name: String
  package var directory: Bool = false
  package var size: Int64 = 0
  package var modified: Date = Date(timeIntervalSince1970: 0)
  package var etag: String = ""
  package var versioned: Bool {
    etag.utf8.count >= 2 && etag.utf8.first == 34 && etag.utf8.last == 34
      && etag.utf8.dropFirst().dropLast().allSatisfy { $0 >= 33 && $0 != 34 && $0 != 127 }
  }

  // Resolve Finder's spelling to the remote name before comparing entries.
  // At this boundary both the name and opaque ETag are protocol bytes.
  // This also applies to Optional, collections and synthesized comparisons.
  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.matchesExactly(rhs)
  }

  func matchesExactly(_ other: Entry) -> Bool {
    directory == other.directory && size == other.size && modified == other.modified
      && name.utf8.elementsEqual(other.name.utf8) && etag.utf8.elementsEqual(other.etag.utf8)
  }

  // Some WebDAV servers return a bare token in PROPFIND and a quoted
  // validator in HTTP. Keep pinning the original for these servers.
  func writeValidator(_ kind: Provider) throws -> String {
    if versioned { return etag }
    if kind == .dav, etag.wholeMatch(of: /[a-zA-Z0-9_.:-]+/) != nil {
      return "\"" + etag + "\""
    }
    throw Failure(L("O servidor não oferece controle de versão seguro."), 409)
  }
  package static let root = Entry(name: "", directory: true)
}

package func L(_ key: String) -> String {
  Bundle.main.localizedString(forKey: key, value: key, table: nil)
}
extension Provider {
  package var label: String {
    switch self {
    case .demo: L("Demonstração")
    case .ftps: L("FTPS explícito")
    case .implicitFTPS: L("FTPS implícito")
    default: rawValue
    }
  }
}
