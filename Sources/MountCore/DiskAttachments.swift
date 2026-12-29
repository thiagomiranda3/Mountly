import DiskArbitration
import Foundation

/// An unmounted disk image can keep its backing file open. Consult DiskImages
/// only for an interrupted session or an ambiguous attachment. Never persist
/// its inventory, which can contain private URLs belonging to other apps.
struct DiskAttachments: Decodable, Sendable {
  private struct Image: Decodable, Sendable {
    let path: String
    let shadow: String?
    let owner: uid_t?
    let entities: [Device]?
    enum CodingKeys: String, CodingKey {
      case path = "image-path"
      case shadow = "shadow-path"
      case owner = "owner-uid"
      case entities = "system-entities"
    }
  }
  private struct Device: Decodable, Sendable {
    let point: String?
    let device: String?
    enum CodingKeys: String, CodingKey {
      case point = "mount-point"
      case device = "dev-entry"
    }
  }

  private let images: [Image]
  static let limit = 4 * 1024 * 1024
  static var unavailable: Failure {
    Failure(
      L("Não foi possível confirmar a ejeção da imagem. Confira o disco no Utilitário de Disco."))
  }
  #if DEBUG
    @TaskLocal static var inventory: (@Sendable () throws -> Data)?
    @TaskLocal static var serviceAvailable: Bool?
  #endif

  // DiskImages may return an empty inventory even when Disk Arbitration
  // cannot be reached. Never turn that into proof that a disk is offline.
  static func requireService() throws {
    #if DEBUG
      if let serviceAvailable {
        if !serviceAvailable { throw unavailable }
        return
      }
    #endif
    guard DASessionCreate(nil) != nil else {
      throw Failure(L("O serviço de discos do macOS não está disponível."))
    }
  }

  static func parse(_ data: Data) throws -> Self {
    guard !data.isEmpty, data.count <= limit,
      let result = try? PropertyListDecoder().decode(Self.self, from: data),
      result.images.count <= 8192,
      result.images.allSatisfy({ !$0.path.isEmpty && !$0.path.utf8.contains(0) })
    else { throw unavailable }
    return result
  }

  func requireDetached(_ shadow: URL) throws {
    let expected = MountTable.comparable(shadow.path).lowercased()
    for image in images {
      guard let file = image.shadow else { continue }
      guard file.hasPrefix("/") else { throw Self.unavailable }
      if MountTable.comparable(file).lowercased() == expected {
        throw Failure(
          L("A montagem anterior continua ativa. Ejete o disco no Finder e tente novamente."))
      }
    }
  }

  func contains(_ image: URL) -> Bool {
    images.contains { $0.path == image.absoluteString }
  }

  /// Only a single device linked to our exact, ephemeral loopback URL can
  /// confirm a successful attachment after a command lost its reply.
  func owns(_ image: URL, point: URL, shadow: URL?, device: String) -> Bool {
    let matches = images.filter { $0.path == image.absoluteString }
    guard matches.count == 1, let current = matches.first, current.owner == geteuid(),
      current.shadow.map(MountTable.comparable) == shadow.map({ MountTable.comparable($0.path) }),
      let entries = current.entities
    else { return false }
    let atPoint = entries.filter {
      $0.point.map(MountTable.comparable) == MountTable.comparable(point.path)
    }
    return atPoint.count == 1 && atPoint[0].device == device
  }

  @concurrent static func current() async throws -> Self {
    try await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) {
      try Task.checkCancellation()
      try requireService()
      #if DEBUG
        if let inventory { return try parse(inventory()) }
      #endif
      let data: Data
      do { data = try query() } catch is CancellationError { throw CancellationError() } catch {
        throw unavailable
      }
      try Task.checkCancellation()
      try requireService()
      return try parse(data)
    }
  }

  private static func query() throws -> Data {
    let process = Process()
    let pipe = Pipe()
    let done = DispatchSemaphore(value: 0)
    process.executableURL = URL(filePath: "/usr/bin/hdiutil")
    process.arguments = ["info", "-plist"]
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardOutput = pipe
    process.terminationHandler = { _ in done.signal() }
    let input = pipe.fileHandleForReading
    defer { try? input.close() }
    try process.run()
    // Termination only targets this read-only query, never a process doing
    // an attach, eject or write.
    defer { if process.isRunning { process.terminate() } }
    let deadline = DispatchTime.now() + .seconds(5)
    var watched = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
      try Task.checkCancellation()
      guard DispatchTime.now() < deadline else { throw unavailable }
      let ready = poll(&watched, 1, 100)
      if ready < 0, errno == EINTR { continue }
      guard ready >= 0, watched.revents & Int16(POLLERR | POLLNVAL) == 0 else { throw unavailable }
      if ready == 0 { continue }
      let count = buffer.withUnsafeMutableBytes { read(watched.fd, $0.baseAddress, $0.count) }
      if count == 0 { break }
      if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
      guard count > 0, count <= limit - bytes.count else { throw unavailable }
      bytes.append(contentsOf: buffer.prefix(count))
    }
    guard done.wait(timeout: deadline) == .success,
      process.terminationReason == .exit, process.terminationStatus == 0
    else { throw unavailable }
    return bytes
  }
}
