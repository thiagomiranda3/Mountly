#if DEBUG
  import MountCore
  import SwiftUI

  /// Drive the live disclosure binding inside one hosting view. This process
  /// receives a private defaults override and never changes the user's setting.
  @MainActor final class ExpansionProbe {
    var expanded: Binding<Bool>?
    var viewport: CGFloat?

    static func exercise(_ model: Manager) async throws {
      for kind in Provider.allCases where kind.web || kind.usesRename || kind.cloud {
        for (width, height) in [(CGFloat(335), CGFloat(320)), (335, 460), (368, 460)] {
          var profile = Profile()
          profile.kind = kind
          let probe = ExpansionProbe()
          probe.viewport = height
          let host = NSHostingView(
            rootView: Editor(model: model, account: Account(profile), close: {}, probe: probe)
              .frame(width: width))
          let window = NSPanel(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
          window.isReleasedWhenClosed = false
          defer { window.close() }
          window.contentView = host
          host.layoutSubtreeIfNeeded()
          try await Task.sleep(for: .milliseconds(60))
          guard let binding = probe.expanded else { throw Failure("No disclosure binding") }
          func firstScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for subview in view.subviews {
              if let found = firstScroll(subview) { return found }
            }
            return nil
          }
          guard let scroll = firstScroll(host) else { throw Failure("No scroll viewport") }
          scroll.scrollerStyle = .legacy
          host.layoutSubtreeIfNeeded()
          let size = host.fittingSize
          let viewport = scroll.frame.height
          var changes = 0
          var heights = [CGFloat]()
          for expanded in [false, true, false, true, false] {
            var previous = scroll.verticalScroller?.isHidden
            var transitions = 0
            withAnimation(.default) { binding.wrappedValue = expanded }
            for _ in 0..<18 {
              try await Task.sleep(for: .milliseconds(12))
              host.layoutSubtreeIfNeeded()
              guard abs(host.fittingSize.height - size.height) < 1,
                abs(scroll.frame.height - viewport) < 1, scroll.scrollerStyle == .legacy
              else { throw Failure("Viewport moved in \(kind) at \(width)") }
              let current = scroll.verticalScroller?.isHidden
              if previous != current { transitions += 1 }
              previous = current
            }
            guard transitions <= 1 else {
              throw Failure("Scrollbar flickered \(transitions) times")
            }
            changes += transitions
            guard let document = scroll.documentView else { throw Failure("Missing form") }
            heights.append(document.frame.height)
            if document.frame.height > viewport + 1 {
              guard scroll.verticalScroller?.isHidden == false else {
                throw Failure("Unreachable controls")
              }
              let bottom = max(0, document.frame.height - scroll.contentSize.height)
              scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
              guard scroll.documentVisibleRect.maxY >= document.bounds.maxY - 1 else {
                throw Failure("Clipped form")
              }
              scroll.contentView.scroll(to: .zero)
            }
          }
          guard heights[1] > heights[0], heights[2] == heights[0], heights[3] == heights[1],
            heights[4] == heights[0]
          else { throw Failure("No stable expansion \(heights)") }
          print(
            "PASS disclosure", kind, width, "viewport", viewport, "document", heights,
            "transitions", changes)
        }
      }
    }
  }
#endif
