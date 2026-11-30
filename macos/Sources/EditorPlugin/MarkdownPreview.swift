import AppKit
import SwiftUI

struct MarkdownPreview: View {
    let text: String
    @State private var rendered: NSAttributedString?

    var body: some View {
        MarkdownPreviewView(rendered: rendered)
            .overlay {
                if rendered == nil { ProgressView().controlSize(.small) }
            }
            .task(id: text) {
                // Coalesce edits so typing does not trigger a parse for every key.
                if rendered != nil {
                    do { try await Task.sleep(for: .milliseconds(150)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                rendered = (try? MarkdownRenderer.render(text, style: .preview))
                    ?? NSAttributedString(string: "Couldn’t render this Markdown.", attributes: [.foregroundColor: NSColor.secondaryLabelColor])
            }
    }
}

private struct MarkdownPreviewView: NSViewRepresentable {
    let rendered: NSAttributedString?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.autohidesScrollers = true
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.textContainerInset = NSSize(width: 16, height: 12)
            textView.setAccessibilityLabel("Markdown preview")
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let rendered, context.coordinator.rendered !== rendered,
              let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.rendered = rendered
        textView.textStorage?.setAttributedString(rendered)
    }

    final class Coordinator {
        var rendered: NSAttributedString?
    }
}
