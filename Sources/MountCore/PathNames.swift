import Foundation

// The slash in a path is a byte separator even when a following mark joins
// it into one Swift Character. Keep the exact spelling for remote operations.
extension String {
  package var remoteParts: [String] {
    utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
  }

  package var remoteName: String? {
    let bytes = utf8
    guard let end = bytes.lastIndex(where: { $0 != 47 }) else { return nil }
    let segment = bytes[...end]
    guard let slash = segment.lastIndex(of: 47) else {
      return String(decoding: segment, as: UTF8.self)
    }
    return String(decoding: segment[segment.index(after: slash)...], as: UTF8.self)
  }

  package var remoteParent: String {
    guard utf8.contains(47) else { return "" }
    return remoteParts.dropLast().joined(separator: "/")
  }

  // The event stream can normalize the mount point. Compare that local
  // prefix canonically if necessary, preserving every byte after its slash.
  func relativeLocalPath(to root: String) -> String? {
    let bytes = utf8
    guard root.utf8.last == 47 else { return nil }
    if bytes.starts(with: root.utf8) {
      return String(decoding: bytes.dropFirst(root.utf8.count), as: UTF8.self)
    }
    var slash = root.utf8.count { $0 == 47 }
    for i in bytes.indices where bytes[i] == 47 {
      slash -= 1
      if slash == 0 {
        guard String(decoding: bytes[...i], as: UTF8.self) == root else { return nil }
        return String(decoding: bytes[bytes.index(after: i)...], as: UTF8.self)
      }
    }
    return nil
  }

  package func appendingRemote(_ part: String) -> String { isEmpty ? part : self + "/" + part }
}

package func validComponent(_ name: String) -> Bool {
  !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(47)
    && name.rangeOfCharacter(from: .controlCharacters) == nil && name.utf8.count <= 255
}
package func pathParts(_ path: String) throws -> [String] {
  guard path.utf8.count <= 4096 else { throw Failure(L("Caminho muito longo."), 400) }
  let parts = path.remoteParts
  guard parts.count <= 128, parts.allSatisfy(validComponent) else {
    throw Failure(L("Caminho inválido."), 400)
  }
  return parts
}
