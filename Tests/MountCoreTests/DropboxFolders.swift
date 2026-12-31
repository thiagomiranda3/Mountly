import Foundation
import Testing

@testable import MountCore

#if DEBUG
  private func folderData(_ override: [String: Any] = [:]) throws -> Data {
    var item: [String: Any] = [
      ".tag": "folder", "path_display": "/Equipe/Férias", "name": "Férias", "id": "id:Test_a-1",
    ]
    item.merge(override) { _, value in value }
    return try JSONSerialization.data(withJSONObject: item)
  }

  @Test func dropboxRequiresAnExactFolderAndAccess() throws {
    let path = "/Equipe/Férias"
    let privateFolder = try DropboxCopyFolder(folderData(), path: path, writing: true)
    #expect(!privateFolder.shared && privateFolder.id == "id:Test_a-1")
    #expect(String(reflecting: privateFolder) == "DropboxCopyFolder")
    let readOnly = try folderData([
      "sharing_info": ["read_only": true, "parent_shared_folder_id": "41"]
    ])
    #expect(try DropboxCopyFolder(readOnly, path: path, writing: false).shared)
    #expect(throws: Failure.self) { try DropboxCopyFolder(readOnly, path: path, writing: true) }
    for bad: [String: Any] in [
      [".tag": "file"], [".tag": "deleted"], ["path_display": "/equipe/Férias"],
      ["name": "Fe\u{301}rias"], ["path_display": "/Equipe/Fe\u{301}rias"], ["name": "Equipe"],
      ["id": "id:"], ["id": "id:t/o"], ["id": "/a"], ["id": "id:\r\nx"], ["id": "id:a:1"],
      ["id": "id:" + String(repeating: "a", count: 254)], ["shared_folder_id": "31"],
      ["sharing_info": ["read_only": false]], ["sharing_info": ["parent_shared_folder_id": "1"]],
      ["sharing_info": ["read_only": false, "parent_shared_folder_id": "1", "no_access": true]],
      ["sharing_info": ["read_only": false, "shared_folder_id": "2", "traverse_only": true]],
      ["sharing_info": ["read_only": false, "shared_folder_id": "/2"]],
      ["sharing_info": ["read_only": false, "shared_folder_id": "1"], "shared_folder_id": "2"],
    ] {
      #expect(throws: Failure.self) {
        try DropboxCopyFolder(folderData(bad), path: path, writing: true)
      }
    }
    var account = try newCopyAccount(.loopback(1))
    for root in ["//", "x/../Y", "x/.Oculta", "id:wrong", "/Equipe/Fe\u{301}rias", "Pasta "] {
      account.profile.root = root
      #expect(account.cloudCopyService == nil)
    }
    for root in ["Equipe/Férias", "/Equipe/Férias/"] {
      account.profile.root = root
      #expect(account.cloudCopyService == .dropbox)
      #expect(try DropboxCopyFolder.path(for: account.profile) == path)
      try DropboxCopyFolder.require(privateFolder, for: account.profile)
      #expect(throws: Failure.self) { try DropboxCopyFolder.require(nil, for: account.profile) }
    }
  }

  @Test func dropboxRecoveryNeverRebindsAnAttemptToANewRoot() throws {
    var account = try newCopyAccount(.loopback(1))
    let name = "\u{301}a.bin"
    let hash = Data(repeating: 17, count: 32)
    let original = try DropboxCopyTarget(name, size: 1, contentHash: hash)
    let old = try CloudCopyIntent(DropboxCopyReview(original, for: account))
    let encoder = PropertyListEncoder()
    func persisted(_ intent: CloudCopyIntent) throws -> CloudCopyIntent {
      try PropertyListDecoder().decode(CloudCopyIntent.self, from: encoder.encode(intent))
    }
    #expect(try persisted(old).dropboxCheck(for: account).name.utf8.elementsEqual(name.utf8))
    let root = account
    account.profile.root = "Equipe/Férias"
    #expect(throws: Failure.self) { try persisted(old).dropboxCheck(for: account) }
    let dir = try DropboxCopyFolder(folderData(), path: "/Equipe/Férias", writing: true)
    let target = try DropboxCopyTarget(name, size: 1, contentHash: hash, folder: dir)
    #expect(target.path.utf8.elementsEqual(("/Equipe/Férias/" + name).utf8))
    #expect(target.remotePath.utf8.elementsEqual(("id:Test_a-1/" + name).utf8))
    let check = try DropboxCopyReview(target, for: account)
    let new = try persisted(CloudCopyIntent(check))
    #expect(try new.dropboxCheck(for: account).destination.folder == dir)
    #expect(throws: Failure.self) { try new.dropboxCheck(for: root) }
    account.profile.root = "/Equipe/FÉRIAS"
    #expect(throws: Failure.self) { try new.dropboxCheck(for: account) }
  }
#endif
