#if DEBUG
  import Foundation
  import Synchronization
  import Testing
  @testable import MountCore

  /// The input manifest belongs to the fixture. Finder's ordinary PUT
  /// contains no trusted length for the entire original selection.
  final class FinderCopyAudit: Sendable {
    struct Item: Sendable {
      let size: Int64
      var puts = 0
      var streams = 0
      var protectedReservations = 0
      var fileDates = 0
      var patches = 0
      var receipt: FinderRoundTrip.Receipt?
      var history = [String]()

      var complete: Bool {
        receipt == .received(size) || (size == 0 && receipt == .reserved)
      }

      mutating func record(_ message: String) {
        if history.count == 12 { history.removeFirst() }
        history.append(message)
      }
    }

    private let items: Mutex<[String: Item]>

    init(expected: [String: Int64]) {
      items = Mutex(expected.mapValues { Item(size: $0) })
    }

    func observe(_ event: UploadEvent) {
      items.withLock { values in
        guard let i = values.index(forKey: event.path) else { return }
        if case .receiving = event.stage {
          values.values[i].receipt = nil
          values.values[i].record(event.provisional ? "create" : "receiving")
        } else if let receipt = FinderRoundTrip.Receipt(event) {
          values.values[i].receipt = receipt
          switch receipt {
          case .reserved: values.values[i].record("reserved")
          case .received(let bytes): values.values[i].record("confirmed \(bytes)")
          case .refused: values.values[i].record("refused")
          default: values.values[i].record(event.localCopyVerified ? "failed with copy" : "failed")
          }
        }
      }
    }

    func upload(_ path: String, size: Int64?) {
      items.withLock { values in
        guard let i = values.index(forKey: path) else { return }
        if size == nil { values.values[i].streams += 1 }
        values.values[i].record(size.map { "declared \($0)" } ?? "chunked")
      }
    }

    func response(_ path: String, _ method: String, _ status: Int, flags: String = "") {
      items.withLock { values in
        guard let i = values.index(forKey: path) else { return }
        if method == "DELETE", status == 403 { values.values[i].protectedReservations += 1 }
        if method == "PUT" {
          values.values[i].puts += 1
          if flags.split(separator: "|").contains("file-date") {
            values.values[i].fileDates += 1
          }
        }
        if method == "PROPPATCH" || method == "PATCH" { values.values[i].patches += 1 }
        values.values[i].record("\(method) \(status)")
      }
    }

    func item(_ path: String) -> Item? { items.withLock { $0[path] } }

    func check(_ kind: Provider) {
      let snapshot = items.withLock { $0 }
      print(
        "COPY metadata", kind.rawValue,
        "PUT", snapshot.values.reduce(0) { $0 + $1.puts },
        "date fields", snapshot.values.reduce(0) { $0 + $1.fileDates },
        "property updates", snapshot.values.reduce(0) { $0 + $1.patches })
      if kind == .implicitFTPS, let file = snapshot["Upload/Amostra + #1.bin"] {
        print("COPY full", kind.rawValue, file.size, file.history.joined(separator: ", "))
      }
      for (path, entry) in snapshot where !entry.complete {
        let state = entry.history.isEmpty ? "no request" : entry.history.joined(separator: ", ")
        Issue.record("\(kind.rawValue) \(path) expected \(entry.size) bytes, observed \(state)")
      }
      if snapshot.values.allSatisfy(\.complete) {
        print(
          "PASS Finder receipts", kind.rawValue, snapshot.count, "files",
          snapshot.values.reduce(Int64(0)) { $0 + $1.size }, "bytes")
      }
    }
  }

  @Test func finderCopyDateAuditDistinguishesPropertiesFromConditions() throws {
    let request = [
      "date": "", "content-length": "", "if-unmodified-since": "", "if-modified-since": "",
      "timeout": "",
    ]
    #expect(!Bridge.carriesFileDate(request.keys))
    for key in ["last-modified", "x-oc-mtime", "x-creation-date"] {
      #expect(Bridge.carriesFileDate([key: ""].keys))
    }
    let audit = FinderCopyAudit(expected: ["input": 1])
    audit.response("input", "PUT", 201)
    audit.response("input", "PUT", 204, flags: "if-match|file-date")
    audit.response("input", "PROPPATCH", 207)
    let observed = try #require(audit.item("input"))
    #expect(observed.puts == 2 && observed.fileDates == 1 && observed.patches == 1)
  }

  @Test func finderSelectionRequiresReceiptForTheWholeOriginal() throws {
    let audit = FinderCopyAudit(expected: ["zero": 0, "big": 3_145_733])
    for name in ["zero", "big"] {
      audit.observe(UploadEvent(id: UUID(), path: name, stage: .confirmed, provisional: true))
      audit.response(name, "PUT", 201)
    }
    #expect(audit.item("zero")?.complete == true)
    #expect(audit.item("big")?.complete == false)
    audit.observe(UploadEvent(id: UUID(), path: "big", stage: .confirmed, confirmedBytes: 131073))
    #expect(audit.item("big")?.complete == false)
    audit.observe(
      UploadEvent(id: UUID(), path: "big", stage: .confirmed, confirmedBytes: 3_145_733))
    #expect(audit.item("big")?.complete == true)
    audit.observe(UploadEvent(id: UUID(), path: "big", stage: .receiving))
    for i in 0..<1200 { audit.response("big", "PROPFIND", i) }
    #expect(audit.item("big")?.complete == false)
    #expect(audit.item("big")?.history.count == 12)
    #expect(audit.item("big")?.history.last == "PROPFIND 1199")
  }
#endif
