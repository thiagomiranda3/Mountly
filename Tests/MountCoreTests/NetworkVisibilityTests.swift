import Foundation
import Testing

@testable import MountCore

@Test func networkVisibilityIsSeparateFromTheLocalDisk() throws {
  for kind in fixtureProviders + [.demo, .drive, .dropbox, .onedrive] {
    var p = Profile()
    p.kind = kind
    p.readOnly = true
    p.localDisk = false
    p.hideLocalDisk = true
    let legacy = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
    #expect(!legacy.hiddenInFinder)
    #expect(legacy.hideNetworkVolume == nil)
    p.hiddenInFinder = true
    #expect(p.hideNetworkVolume == true)
    p.localDisk = true
    #expect(p.hiddenInFinder)
    p.hiddenInFinder = false
    #expect(!p.hiddenInFinder)
    p.localDisk = false
    #expect(p.hiddenInFinder)
    let saved = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
    #expect(saved.hiddenInFinder && saved.hideLocalDisk == false)
    p.hiddenInFinder = false
    #expect(p.hideNetworkVolume == nil)
  }
  for native in [Provider.smb, .nfs] {
    var p = Profile()
    p.kind = native
    p.hiddenInFinder = true
    #expect(!p.hiddenInFinder && p.hideNetworkVolume == nil)
  }
}

@Test func visibilityRespectsTheActiveMountMode() {
  var p = Profile()
  p.kind = .dav
  p.readOnly = false
  p.localDisk = true
  p.localEdits = false
  p.hiddenInFinder = true
  #expect(!p.usesLocalDisk && p.hideNetworkVolume == true)
  p.localEdits = true
  #expect(p.usesLocalDisk && !p.hiddenInFinder)
  p.hiddenInFinder = true
  p.localEdits = false
  p.hiddenInFinder = false
  #expect(p.hideLocalDisk == true && !p.hiddenInFinder)
}
