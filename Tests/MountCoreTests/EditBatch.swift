import Foundation
import Testing

@testable import MountCore

private struct BatchFixture {
  let base = URL.temporaryDirectory.appending(path: UUID().uuidString)
  var root: URL { base.appending(path: "local", directoryHint: .isDirectory) }

  init() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  func dispose() { try? FileManager.default.removeItem(at: base) }
}

@Test func editBatchAgreesWithIndividualStatAcrossMultiplePages() throws {
  let fixture = try BatchFixture()
  defer { fixture.dispose() }
  let fm = FileManager.default
  let root = fixture.root
  let count = 850
  for i in 0..<count {
    let child = root.appending(path: "contrato-ação \(i) ✅.txt", directoryHint: .notDirectory)
    try Data(repeating: 90, count: i % 12).write(to: child, options: .withoutOverwriting)
  }
  try fm.createDirectory(at: root.appending(path: "subpasta"), withIntermediateDirectories: false)
  try fm.createSymbolicLink(at: root.appending(path: "atalho"), withDestinationURL: fixture.base)
  let directory = try CheckedDirectory(root, forReview: true)
  let names = try directory.verifiedForReview(ignoring: EditSession.auxiliary)
  var visited = 0
  let candidates = try directory.previewCandidates(among: names) { name, bytes, modified in
    let url = root.appending(path: name, directoryHint: .notDirectory)
    var state = stat()
    guard lstat(url.path, &state) == 0, state.st_mode & S_IFMT == S_IFREG,
      EditSession.Stamp(bytes: bytes, time: modified) == EditSession.Stamp(state)
    else { throw CheckedDirectory.incomplete }
    visited += 1
    return bytes != 0
  }
  #expect(visited == count)
  #expect(candidates.count == 2 + (count + 11) / 12)
  #expect(candidates.contains("subpasta") && candidates.contains("atalho"))
}

@Test func editBatchRejectsPartialOrChangedMembershipAndRestartsUnsupportedReads() async throws {
  let fixture = try BatchFixture()
  defer { fixture.dispose() }
  let root = fixture.root
  let payload = Data("pendente".utf8)
  try payload.write(to: root.appending(path: "ação.txt"))
  try payload.write(to: root.appending(path: "outro.txt"))
  let dir = try CheckedDirectory(root, forReview: true)
  let all = try dir.verifiedForReview(ignoring: EditSession.auxiliary)
  let name = try #require(all.first { $0 == "ação.txt" })
  let other =
    name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
    ? name.decomposedStringWithCanonicalMapping : name.precomposedStringWithCanonicalMapping
  var state = stat()
  try #require(lstat(root.path, &state) == 0)
  let device = state.st_dev
  func row(_ name: String, _ wrong: Bool = false, length: off_t? = 8) -> DirectoryBatch.Row {
    .init(
      name: name, type: VREG.rawValue, time: timespec(), device: wrong ? ~device : device,
      bytes: length)
  }
  func selected(_ rows: [DirectoryBatch.Row], complete: Bool = true) throws -> [String] {
    try dir.previewCandidates(
      among: all,
      read: { _, visit in
        for record in rows { try visit(record) }
        return complete
      },
      unchanged: { _, _, _ in true }
    )
  }
  let first = row(name)
  let last = row("outro.txt")
  #expect(try selected([last, first]).isEmpty)
  #expect(try selected([first], complete: false) == all)
  #expect(try selected([first, row("outro.txt", length: nil)]) == ["outro.txt"])
  for faulty in [
    [first], [last, first, first], [first, row("novo.txt"), last],
    [last, row(other)], [last, row(name, true)],
  ] {
    #expect(throws: Failure.self) { try selected(faulty) }
  }
  let interrupted = Task {
    try dir.previewCandidates(
      among: all,
      read: { _, visit in
        try visit(first)
        withUnsafeCurrentTask { $0?.cancel() }
        return false
      },
      unchanged: { _, _, _ in true }
    )
  }
  await #expect(throws: CancellationError.self) { _ = try await interrupted.value }
  let preserved = fixture.base.appending(path: "preserved")
  #expect(throws: Failure.self) {
    try dir.previewCandidates(
      among: all,
      read: { _, visit in
        try visit(first)
        try FileManager.default.moveItem(at: root, to: preserved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try visit(last)
        return true
      },
      unchanged: { _, _, _ in true }
    )
  }
  #expect(try Data(contentsOf: preserved.appending(path: name)) == payload)
  #expect(throws: Failure.self) { try selected([first, last]) }
}

@Test func editBatchRejectsMalformedPackedRegularFile() throws {
  let fixture = try BatchFixture()
  defer { fixture.dispose() }
  let root = fixture.root
  try Data([1, 2, 3]).write(to: root.appending(path: "fila"))
  let options = DirectoryBatch.edit
  let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
  try #require(fd >= 0)
  defer { close(fd) }
  var words = [UInt64](repeating: 0, count: 1024)
  let data = try words.withUnsafeMutableBytes { raw -> Data in
    var request = attrlist()
    request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    request.commonattr = options.required
    request.fileattr = options.fileFields
    let count = getattrlistbulk(
      fd, &request, raw.baseAddress, raw.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
    try #require(count == 1)
    let length = Int(raw.loadUnaligned(as: UInt32.self))
    try #require(length >= 68 && length <= raw.count)
    return Data(raw.prefix(length))
  }
  func decode(_ bytes: Data) throws -> [DirectoryBatch.Row] {
    var rows = [DirectoryBatch.Row]()
    try bytes.withUnsafeBytes { raw in try options.parse(raw, count: 1) { rows.append($0) } }
    return rows
  }
  let row = try #require(try decode(data).first)
  #expect(row.name == "fila" && row.bytes == 3)
  #expect(throws: Failure.self) { try decode(data.dropLast()) }
  var unexpected = data
  unexpected.withUnsafeMutableBytes {
    $0.storeBytes(
      of: options.required | attrgroup_t(ATTR_CMN_CRTIME),
      toByteOffset: MemoryLayout<UInt32>.size, as: attrgroup_t.self)
  }
  #expect(throws: Failure.self) { try decode(unexpected) }
  // 4-byte length, flags, error, name ref, device, kind, mtime, data length.
  let reference = 4 + MemoryLayout<attribute_set_t>.size + 4
  let time =
    reference + MemoryLayout<attrreference_t>.size + MemoryLayout<dev_t>.size
    + MemoryLayout<fsobj_type_t>.size
  let length = time + MemoryLayout<timespec>.size
  for (position, value) in [
    (reference, UInt32(length - reference)), (time + 8, 1_000_000_000), (length + 4, UInt32.max),
  ] {
    var malformed = data
    malformed.withUnsafeMutableBytes {
      $0.storeBytes(of: value, toByteOffset: position, as: UInt32.self)
    }
    #expect(throws: Failure.self) { try decode(malformed) }
  }
}

@Test func editBatchUsesConfirmedStampAndExFATDateRounding() {
  let original = Entry(name: "test", size: 3, modified: Date(timeIntervalSince1970: 1_700_000_001))
  let initial = EditSession.Stamp(bytes: 3, time: timespec(tv_sec: 1_700_000_000, tv_nsec: 0))
  let precise = EditSession.Stamp(bytes: 3, time: timespec(tv_sec: 1_700_000_000, tv_nsec: 1))
  let previous = EditSession.Revision(local: precise, remote: original, content: Data())
  #expect(EditSession.unchanged(initial, previous: nil, original: original))
  #expect(!EditSession.unchanged(precise, previous: nil, original: original))
  #expect(!EditSession.unchanged(initial, previous: previous, original: original))
  #expect(EditSession.unchanged(precise, previous: previous, original: nil))
  #expect(!EditSession.unchanged(initial, previous: nil, original: nil))
  var folder = original
  folder.directory = true
  #expect(!EditSession.unchanged(initial, previous: nil, original: folder))
}
