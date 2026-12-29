import Foundation

extension CatalogBody {
  /// All callbacks are provisional until the parser and final page succeed.
  /// Bound decoded memory to one input slice plus one index page.
  func pages(
    in path: String, limit: Int, check: @escaping () throws -> Void,
    append: @escaping ([Entry]) throws -> Void
  ) throws {
    var page = [Entry]()
    var rows = 0
    var pending: [Entry]?
    var names: CatalogNames?
    func process(_ items: [Entry], last: Bool) throws {
      try check()
      try ExFAT.validate(items, in: path)
      _ = try Listing.checked(items, in: path)
      if !last && names == nil { names = try CatalogNames() }
      if let names {
        for item in items { try names.check(item.name, folder: path) }
      }
      try append(items)
    }
    // Defer opening the temporary uniqueness index for a one-page folder.
    try batches(in: path) { items in
      try check()
      guard items.count <= limit - rows else {
        throw Compatibility.failure(
          L("O catálogo excede o limite de um milhão de itens."), at: path, network: false)
      }
      rows += items.count
      for item in items {
        if let full = pending {
          try process(full, last: false)
          pending = nil
        }
        page.append(item)
        if page.count == CatalogCodec.pageSize {
          pending = page
          page = []
        }
      }
    }
    if let pending { try process(pending, last: true) }
    if !page.isEmpty { try process(page, last: true) }
    try check()
  }
}

/// A single current directory can outlive its transport operation. Keep only
/// its page bounds in RAM and discard it when the ordinary listing cache expires.
final class CatalogRecheck {
  let path: String
  let date: ContinuousClock.Instant
  let file: CatalogFile
  let pages: [LargeCatalog.Page]

  init(_ body: CatalogBody, path: String, keepFree: Int64, check: @escaping () throws -> Void)
    throws
  {
    let file = try CatalogFile(keepFree: keepFree)
    var pages = [LargeCatalog.Page]()
    let now = ContinuousClock.now
    try body.pages(in: path, limit: LargeCatalog.limit, check: check) { items in
      pages.append(try LargeCatalog.Page.write(items, folder: path, to: file))
    }
    self.path = path
    self.date = now
    self.file = file
    self.pages = pages
  }

  func find(_ name: String) throws -> Entry? {
    for page in pages where page.first <= name && page.last >= name {
      let items = try CatalogCodec.unpack(file.read(page.slice), count: page.count)
      if let found = items.first(where: { $0.name == name }) { return found }
    }
    return nil
  }
}
