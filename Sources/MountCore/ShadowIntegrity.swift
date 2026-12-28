import Foundation

/// DiskImages owns the shadow format. Check its byte stream only while detached.
enum ShadowIntegrity: Codable, Equatable {
  case writing
  case closed(bytes: Int64, digest: Data)

  static var damaged: Failure {
    Failure(
      L(
        "Não foi possível conferir as edições locais. Preserve a pasta do disco para recuperação e revise todos os arquivos alterados."
      ))
  }

  struct Identity: Equatable {
    let device: dev_t
    let inode: ino_t
    let stamp: EditSession.Stamp
    let seconds: Int
    let nanos: Int
    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      stamp = .init(info)
      seconds = info.st_ctimespec.tv_sec
      nanos = info.st_ctimespec.tv_nsec
    }
  }

  static func identity(_ url: URL) throws -> Identity? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw damaged
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size > 0 else {
      throw damaged
    }
    return Identity(info)
  }

  static func capture(_ url: URL, _ before: Identity) throws -> Self {
    let hash = try fileDigest(url)
    guard try identity(url) == before else { throw damaged }
    return .closed(bytes: before.stamp.bytes, digest: hash)
  }

  static func verify(_ url: URL, against saved: Self?) throws -> Identity? {
    let current = try identity(url)
    if case .closed(let bytes, _) = saved {
      guard let current, current.stamp.bytes == bytes, try capture(url, current) == saved else {
        throw damaged
      }
    }
    return current
  }
}

// A mounted image changes continuously. Track only invariants of its backing
// file and stop trusting the session permanently after a discontinuity.
struct LiveShadow {
  private var last: ShadowIntegrity.Identity?

  init(_ first: ShadowIntegrity.Identity) { last = first }

  mutating func check(_ url: URL) throws {
    let prior = last
    last = nil
    guard let prior, let now = try ShadowIntegrity.identity(url),
      prior.device == now.device, prior.inode == now.inode,
      prior.stamp.bytes <= now.stamp.bytes
    else { throw ShadowIntegrity.damaged }
    last = now
  }
}
