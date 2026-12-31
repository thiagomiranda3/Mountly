import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func finderLayoutRefusalDoesNotShowASaveWarning() async throws {
  var p = Profile()
  p.kind = .dav
  p.name = "Reserved metadata"
  p.host = "127.0.0.1"
  p.port = 1
  p.allowPlain = true
  p.readOnly = false
  p.localDisk = false
  let storage = try Storage(Account(p))
  let warnings = Mutex<[String]>([])
  let volume = try await NetworkVolume(storage) { event in
    if case .refused = event.stage {
      warnings.withLock { $0.append(event.path) }
    }
  }
  defer { volume.stop() }
  let agent = ["User-Agent": "WebDAVFS/3.0.0"]
  let body = Data([1, 2, 3])
  for path in [".DS_Store", "Fotos/.DS_Store"] {
    let result = try await volume.call("PUT", path, agent, data: body)
    #expect(result.status == 403)
  }
  #expect(warnings.withLock { $0 }.isEmpty)
  for path in ["Fotos/.DS_Store", "Fotos/.DS_Store/Report", ".Trashes/document.rtf"] {
    let result = try await volume.call(
      "PUT", path, path == "Fotos/.DS_Store" ? [:] : agent, data: body)
    #expect(result.status == 403)
  }
  #expect(
    warnings.withLock { $0 } == [
      "Fotos/.DS_Store", "Fotos/.DS_Store/Report", ".Trashes/document.rtf",
    ])
  let stats = await storage.statistics()
  #expect(stats.requests == 0)
}
