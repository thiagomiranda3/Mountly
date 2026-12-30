#if DEBUG
  import CryptoKit
  import Foundation

  extension StoredOriginals {
    /// Small, disposable on-disk catalog for the two UI languages. Never
    /// create a real image, open a connection, or touch an existing profile.
    @concurrent package static func auditFixture(_ profile: Profile) async throws -> URL {
      struct Index: Encodable {
        struct Image: Encodable { let directories: [LocalImage.Directory] }
        let target: String
        let sealed = true
        let image: Image
      }
      let root = EditSession.root
      guard profile.kind == .demo, CommandLine.arguments.contains("--smoke-test"),
        root.deletingLastPathComponent().standardizedFileURL.path
          == URL.temporaryDirectory.standardizedFileURL.path
      else { throw Failure("Expected temporary disk directory") }
      let fm = FileManager.default
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let folder = root.appending(path: profile.id.uuidString)
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      do {
        let originals = folder.appending(path: "Originals")
        try fm.createDirectory(at: originals, withIntermediateDirectories: false)
        try Data().write(to: folder.appending(path: "session.lock"), options: .withoutOverwriting)
        var entries = [
          Entry(name: "Empty.txt", size: 0), Entry(name: "Absent.txt", size: 4),
          Entry(name: "Short.txt", size: 10), Entry(name: "Other.csv", size: 0),
        ]
        try Data([1]).write(to: EditSession.savedFile(originals, "Short.txt"))
        for index in 1...14 {
          let name = "Project-\(index).txt"
          let content = Data(repeating: UInt8(index), count: index == 1 ? 524_301 : index)
          let file = EditSession.savedFile(originals, name)
          entries.append(Entry(name: name, size: Int64(content.count)))
          if index.isMultiple(of: 2) || index == 1 {
            let source = folder.appending(path: UUID().uuidString)
            try content.write(to: source, options: .withoutOverwriting)
            try OriginalIntegrity.install(
              source, as: file, size: Int64(content.count),
              expected: Data(SHA256.hash(data: content)))
            if index == 1 {
              let blocks = file.appendingPathExtension("blocks")
              var table = try Data(contentsOf: blocks)
              table[0] ^= 1
              try table.write(to: blocks)
            }
          } else {
            // Right size, no integrity marker.
            try content.write(to: file, options: .withoutOverwriting)
          }
        }
        let sample = "Studio-mix.wav"
        let bytes = Data(repeating: 0x41, count: 1_048_585)
        let source = folder.appending(path: UUID().uuidString)
        let stored = EditSession.savedFile(originals, sample)
        try bytes.write(to: source, options: .withoutOverwriting)
        try OriginalIntegrity.install(
          source, as: stored, size: Int64(bytes.count), expected: Data(SHA256.hash(data: bytes)))
        try fm.removeItem(at: stored.appendingPathExtension("blocks"))
        entries.append(Entry(name: sample, size: Int64(bytes.count)))
        try DiskState.write(
          Index(
            target: EditSession.diskTarget(profile),
            image: .init(directories: [
              .init(path: "/", items: [Entry(name: "Files", directory: true)], bytes: 96),
              .init(path: "", items: entries, bytes: entries.count * 96),
            ])), to: folder.appending(path: "base.plist"))
        return folder
      } catch {
        try? fm.removeItem(at: folder)
        throw error
      }
    }
  }
#endif
