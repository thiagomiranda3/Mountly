import Foundation

/// A stable release requires an exact three-component numeric version.
/// Compare integer components only. Refuse aliases, build suffixes and
/// leading-zero spellings instead of guessing their precedence.
package struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
  private let numbers: [UInt32]
  package var description: String { numbers.map(String.init).joined(separator: ".") }

  package init?(_ string: String) {
    guard string.utf8.count <= 32 else { return nil }
    let parts = string.split(separator: ".", omittingEmptySubsequences: false)
    let numbers = parts.compactMap { UInt32($0) }
    guard parts.count == 3, numbers.count == 3 else { return nil }
    self.numbers = numbers
    guard description == string else { return nil }
  }
  package static func < (a: Self, b: Self) -> Bool {
    a.numbers.lexicographicallyPrecedes(b.numbers)
  }
  package func newer(than installed: String, channel: String) -> Bool {
    guard let current = Self(installed) else { return false }
    return self > current || (self == current && !channel.isEmpty)
  }
}

package enum ReleaseCatalog {
  static let repositoryID: Int64 = 1_513_954_265
  static let publisherID: Int64 = 4_466_443
  static let repository = "thiagomiranda3/Mountly"
  static let endpoint = "https://api.github.com/repos/" + repository
  static let maximumPackage: Int64 = 256 << 20

  package static var invalid: Failure {
    Failure(L("Não foi possível conferir a origem ou a integridade da atualização."))
  }

  struct Publisher: Decodable {
    let id: Int64
    let login: String
    var trusted: Bool { id == publisherID && login == "thiagomiranda3" }
  }
  struct Repository: Decodable {
    let id: Int64
    enum CodingKeys: String, CodingKey {
      case id, owner, archived, disabled, visibility
      case fullName = "full_name"
    }
    let fullName: String
    let owner: Publisher
    let archived: Bool
    let disabled: Bool
    let visibility: String
  }
  struct Release: Decodable {
    enum CodingKeys: String, CodingKey {
      case draft, prerelease, immutable, author, assets
      case tagName = "tag_name"
    }
    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let immutable: Bool?
    let author: Publisher?
    let assets: [Asset]?
    var version: ReleaseVersion? {
      guard !draft, !prerelease, tagName.hasPrefix("v") else { return nil }
      return ReleaseVersion(String(tagName.dropFirst()))
    }
  }
  struct Asset: Decodable {
    let id: Int64
    let state: String
    let name: String
    let size: Int64
    let digest: String?
    let uploader: Publisher?
  }
  package struct Package: Equatable, Sendable {
    package let version: ReleaseVersion
    let id: Int64
    let size: Int64
    let hash: Data
    var url: URL { URL(string: endpoint + "/releases/assets/" + String(id))! }
    func verify(_ file: URL) throws {
      var info = stat()
      guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_size == size, info.st_nlink == 1, try fileDigest(file) == hash
      else { throw invalid }
    }
  }
  package struct Offer: Sendable {
    package let version: ReleaseVersion
    package let package: Package?
  }

  static var architecture: String {
    #if arch(arm64)
      "arm64"
    #elseif arch(x86_64)
      "x86_64"
    #else
      "unsupported"
    #endif
  }

  static func inspect(repository data: Data, releases: Data) throws -> Offer? {
    let decoder = JSONDecoder()
    let repo = try decoder.decode(Repository.self, from: data)
    guard repo.id == repositoryID, repo.fullName == repository, repo.owner.trusted,
      !repo.archived, !repo.disabled, repo.visibility == "public"
    else { throw invalid }
    let items = try decoder.decode([Release].self, from: releases)
    guard let latest = items.compactMap(\.version).max() else { return nil }
    // Never silently fall back to a different installer when the latest
    // stable release is missing a trusted immutable asset.
    let unavailable = Offer(version: latest, package: nil)
    let selected = items.filter { $0.version == latest }
    guard selected.count == 1, let release = selected.first,
      release.immutable == true, release.author?.trusted == true
    else { return unavailable }
    let name = "Mountly-" + latest.description + "-" + architecture + ".dmg"
    let matches = (release.assets ?? []).filter { $0.name == name }
    guard matches.count == 1, let asset = matches.first, asset.id > 0,
      asset.uploader?.trusted == true, asset.state == "uploaded", asset.size > 0,
      asset.size <= maximumPackage, let digest = asset.digest,
      digest.hasPrefix("sha256:"), digest.utf8.count == 71
    else { return unavailable }
    let hex = Array(digest.utf8.dropFirst(7))
    var bytes = Data()
    for i in stride(from: 0, to: 64, by: 2) {
      let pair = hex[i..<(i + 2)]
      guard pair.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        let value = UInt8(String(decoding: pair, as: UTF8.self), radix: 16)
      else { return unavailable }
      bytes.append(value)
    }
    return Offer(
      version: latest,
      package: Package(version: latest, id: asset.id, size: asset.size, hash: bytes))
  }
}

/// No credentials, user cookies, ambient API tokens, mutable download URLs
/// or third-party release links are read from the feed.
private final class ReleaseDelegate: NSObject, URLSessionDownloadDelegate {
  let limit: Int64
  let binary: Bool
  init(limit: Int64, binary: Bool) {
    self.limit = limit
    self.binary = binary
  }
  static func delivery(_ url: URL) -> Bool {
    url.scheme == "https" && url.port == nil && url.user == nil && url.password == nil
      && url.fragment == nil
      && ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(
        url.host)
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard binary, response.statusCode == 302, response.url?.host == "api.github.com",
      let url = request.url, Self.delivery(url)
    else {
      completionHandler(nil)
      return
    }
    completionHandler(URLRequest(url: url, timeoutInterval: 45))
  }
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
  }
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {}
}

extension ReleaseCatalog {
  private static func fetch(_ url: URL, limit: Int64, binary: Bool, automatic: Bool) async throws
    -> URL
  {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = binary ? 180 : 25
    if automatic {
      config.allowsExpensiveNetworkAccess = false
      config.allowsConstrainedNetworkAccess = false
    }
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: binary ? 45 : 12)
    request.setValue(
      binary ? "application/octet-stream" : "application/vnd.github+json",
      forHTTPHeaderField: "Accept")
    let delegate = ReleaseDelegate(limit: limit, binary: binary)
    let (file, response) = try await session.download(for: request, delegate: delegate)
    var keep = false
    defer { if !keep { unlink(file.path) } }
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      let final = response.url, final == url || (binary && ReleaseDelegate.delivery(final)),
      let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      bytes > 0, bytes <= limit
    else { throw invalid }
    try Task.checkCancellation()
    keep = true
    return file
  }

  @concurrent package static func check(automatic: Bool) async throws -> Offer? {
    let info = try await fetch(
      URL(string: endpoint)!, limit: 512 << 10, binary: false, automatic: automatic)
    defer { unlink(info.path) }
    let items = try await fetch(
      URL(string: endpoint + "/releases?per_page=50")!,
      limit: 4 << 20, binary: false, automatic: automatic)
    defer { unlink(items.path) }
    return try inspect(repository: Data(contentsOf: info), releases: Data(contentsOf: items))
  }

  @concurrent package static func download(_ package: Package, to destination: URL) async throws {
    let file = try await fetch(package.url, limit: package.size, binary: true, automatic: true)
    defer { unlink(file.path) }
    try package.verify(file)
    try FileManager.default.copyItem(at: file, to: destination)
    try package.verify(destination)
  }
}
