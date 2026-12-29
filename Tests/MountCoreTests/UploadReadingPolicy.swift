import Foundation
import Testing

@testable import MountCore

@Test func foregroundReadsRespectSpellingAndPrivateNames() {
  let entries = [
    Entry(name: "Mountly-lock-own", directory: true),
    Entry(name: "Mountly-lock-peer", directory: true),
    Entry(name: "Foto.jpg", size: 20),
  ]
  let gate = UploadReads(
    "Estúdio/Álbum/Foto.jpg", session: 3, directory: "Estúdio/Álbum", entries: entries,
    claim: "Mountly-lock-own")
  #expect(gate.allows("Estúdio/Álbum/Outro.jpg"))
  #expect(gate.allows("Estúdio/Outro"))
  #expect(gate.allows("Estúdio"))
  #expect(gate.allows(""))
  #expect(gate.allows("Estúdio/Álbum", directoryInfo: true))
  #expect(!gate.allows("Estúdio/Álbum"))
  #expect(!gate.allows("Estúdio/Álbum/Foto.jpg"))
  #expect(!gate.allows("Estu\u{301}dio/A\u{301}LBUM/FOTO.JPG"))
  #expect(!gate.allows("ESTÚDIO/Álbum/foto.jpg/another"))
  #expect(!gate.allows("Estúdio/Álbum/Mountly-upload-blah.partial"))
  #expect(!gate.allows("Estúdio/Álbum/mountly-LOCK-own"))
  #expect(!gate.allows("Estúdio/Álbum/../file"))
  #expect(gate.listing("Estúdio/Álbum") == Array(entries.dropFirst()))
  #expect(gate.listing("Estu\u{301}dio/A\u{301}lbum") == Array(entries.dropFirst()))
  #expect(gate.listing("Estúdio/álbum") == nil)
  #expect(gate.listing("Estúdio") == nil)
  #expect(gate.currentReader == nil)
}

@Test func foregroundReadsDistinguishRootAndCombiningMark() {
  let root = UploadReads(
    "\u{301}Note", session: 0, directory: "", entries: [], claim: nil)
  #expect(root.listing("") == [])
  #expect(!root.allows("\u{301}NOTE"))
  #expect(!root.allows("\u{301}Note/sub"))
  #expect(root.allows("Note/sub"))
  #expect(!root.allows(""))
  #expect(root.allows("", directoryInfo: true))

  let nested = UploadReads(
    "x/\u{301}Note", session: 0, directory: "x", entries: nil, claim: nil)
  #expect(!nested.allows("x"))
  #expect(!nested.allows("X/\u{301}note"))
  #expect(nested.allows("x/Note"))
  #expect(nested.listing("x") == nil)
}
