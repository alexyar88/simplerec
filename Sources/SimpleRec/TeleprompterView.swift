import AppKit
import SwiftUI

final class PrompterPosition: ObservableObject {
    @Published var offset = 0.0
}

struct TeleprompterView: NSViewRepresentable {
    @ObservedObject var model: AppModel
    @ObservedObject var position: PrompterPosition
    func makeNSView(context: Context) -> PromptTextView {
        let view = PromptTextView()
        view.onScroll = { [weak model] in model?.manualScroll($0) }
        view.onMetrics = { [weak model] height, viewportHeight, offsets in
            DispatchQueue.main.async { model?.setMetrics(height: height, viewportHeight: viewportHeight, paragraphs: offsets) }
        }
        return view
    }
    func updateNSView(_ view: PromptTextView, context: Context) {
        view.configure(text: model.settings.script, size: model.settings.layout.fontSize, offset: position.offset)
    }
}

final class PromptTextView: NSView {
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer()
    private var currentText = ""
    private var currentSize = 0.0
    private var lastSize = CGSize.zero
    private var scrollOffset = 0.0
    var onScroll: ((Double) -> Void)?
    var onMetrics: ((Double, Double, [Double]) -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override init(frame: NSRect) {
        super.init(frame: frame)
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        container.lineFragmentPadding = 10
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Текст суфлёра")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(text: String, size: Double, offset: Double) {
        if currentText != text || currentSize != size {
            currentText = text; currentSize = size
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = size * 0.2
            paragraph.paragraphSpacing = size * 0.4
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            storage.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .shadow: shadow,
                .paragraphStyle: paragraph
            ]))
            if let regex = try? NSRegularExpression(pattern: #"\[[^\]]*\]"#) {
                let string = storage.string as NSString
                for match in regex.matches(in: storage.string, range: NSRange(location: 0, length: string.length)) {
                    storage.addAttributes([.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: size * 0.85, weight: .regular)], range: match.range)
                }
            }
            setAccessibilityValue(storage.string)
            refreshLayout()
        }
        if scrollOffset != offset {
            scrollOffset = offset
            needsDisplay = true
        }
    }
    override func layout() {
        super.layout()
        if abs(lastSize.width - bounds.width) > 0.5 || abs(lastSize.height - bounds.height) > 0.5 { refreshLayout() }
    }
    private func refreshLayout() {
        lastSize = bounds.size
        container.containerSize = NSSize(width: max(40, bounds.width), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let height = layoutManager.usedRect(for: container).height
        let text = storage.string as NSString
        var offsets = [Double]()
        var location = 0
        while location < text.length {
            let range = text.paragraphRange(for: NSRange(location: location, length: 0))
            if !text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                offsets.append(layoutManager.boundingRect(forGlyphRange: glyphs, in: container).minY)
            }
            location = NSMaxRange(range)
        }
        onMetrics?(height, bounds.height, offsets.isEmpty ? [0] : offsets)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let visible = CGRect(x: 0, y: scrollOffset, width: bounds.width, height: bounds.height)
        let range = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        layoutManager.drawGlyphs(forGlyphRange: range, at: CGPoint(x: 0, y: -scrollOffset))
    }
    override func scrollWheel(with event: NSEvent) {
        onScroll?(-Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 1 : 9))
    }
}
