import AppKit
import SwiftUI

@MainActor
final class TurnSelection: ObservableObject {
    weak var field: QuoteTextView?
}

/// The reader and the native selection menu share the same string, including original line breaks.
struct QuotedTurnText: NSViewRepresentable {
    let text: String
    let query: String
    let selection: TurnSelection
    let draft: (NSRange?) -> Void

    func makeNSView(context: Context) -> QuoteTextView {
        let view = QuoteTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: QuoteTextView, context: Context) {
        selection.field = view
        view.draft = draft
        guard view.string != text || view.lastQuery != query else { return }
        let oldSelection = view.string == text ? view.selectedRange() : NSRange(location: 0, length: 0)
        view.lastQuery = query
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let body = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ])
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var start = text.startIndex
        while !term.isEmpty, start < text.endIndex,
              let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: start..<text.endIndex) {
            body.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.45),
                              range: NSRange(range, in: text))
            start = range.upperBound
        }
        view.textStorage?.setAttributedString(body)
        view.setSelectedRange(oldSelection)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: QuoteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let layout = view.layoutManager, let container = view.textContainer else { return nil }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: max(18, ceil(layout.usedRect(for: container).height)))
    }
}

final class QuoteTextView: NSTextView {
    var lastQuery: String?
    var draft: ((NSRange?) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let title = selectedRange().length > 0 ? "Crear tarea en Llama con la selección" : "Crear tarea en Llama con este turno"
        let item = NSMenuItem(title: title, action: #selector(sendQuote), keyEquivalent: "")
        item.target = self
        menu.insertItem(NSMenuItem.separator(), at: 0)
        menu.insertItem(item, at: 0)
        return menu
    }

    @objc func sendQuote() {
        let range = selectedRange()
        draft?(range.length > 0 ? range : nil)
    }
}
