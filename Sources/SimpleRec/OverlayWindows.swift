import AppKit
import SwiftUI

enum OverlayKind: Hashable { case preview, prompter }

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Restore onto an available screen after a monitor is disconnected. AppKit coordinates.
enum WindowPlacement {
    static func fitted(_ requested: CGRect, screens: [CGRect], minimum: CGSize, aspect: CGFloat? = nil) -> CGRect {
        guard !screens.isEmpty else { return requested }
        let valid = requested.origin.x.isFinite && requested.origin.y.isFinite && requested.width.isFinite && requested.height.isFinite
            && requested.width > 0 && requested.height > 0
        let rect = valid ? requested : CGRect(origin: screens[0].origin, size: minimum)
        let screen = screens.max { a, b in
            func score(_ bounds: CGRect) -> CGFloat {
                let intersection = bounds.intersection(rect)
                if !intersection.isNull { return intersection.width * intersection.height }
                return -hypot(bounds.midX - rect.midX, bounds.midY - rect.midY)
            }
            return score(a) < score(b)
        }!
        var width = min(screen.width, max(minimum.width, rect.width))
        var height = min(screen.height, max(minimum.height, rect.height))
        if let aspect {
            height = min(max(minimum.height, rect.height), screen.height, screen.width / aspect)
            width = height * aspect
        }
        return CGRect(x: min(max(rect.minX, screen.minX), screen.maxX - width),
                      y: min(max(rect.maxY - height, screen.minY), screen.maxY - height), width: width, height: height)
    }
}

struct OverlayContent: View {
    @ObservedObject var model: AppModel
    let kind: OverlayKind
    let onStart: (FrameRegion) -> Void
    let onChange: (FrameRegion, CGSize) -> Void
    let onEnd: () -> Void
    @State private var hovering = false

    var body: some View {
        surface
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.22), lineWidth: 1).allowsHitTesting(false))
            .opacity(kind == .preview ? min(1, max(0.15, model.workspace.previewOpacity)) : 1)
            .overlay(interaction)
            .overlay(alignment: .topTrailing) { closeButton }
            .overlay { messages }
            .overlay(alignment: .bottom) { recordingIndicator }
            .onHover { hovering = $0 }
            .preferredColorScheme(.dark).tint(DeskStyle.accent)
            .help(kind == .prompter ? "Перетащите текст. Размер — за края и углы, прокрутка — колёсиком." : "Перетащите изображение. Размер — за края и углы.")
            .accessibilityAction(named: Text(kind == .prompter ? "Скрыть суфлёр" : "Скрыть превью"), hide)
    }
    @ViewBuilder private var surface: some View {
        ZStack {
            if kind == .preview {
                CameraImage(model: model).background(.black)
            } else {
                // Preserve a hit surface even when the background looks fully transparent.
                Color(red: 0.055, green: 0.06, blue: 0.07).opacity(max(0.001, model.workspace.prompterBackground))
                if model.hasScript {
                    TeleprompterView(model: model, position: model.prompterPosition)
                        .padding(.horizontal, 6).padding(.vertical, 14)
                        .mask {
                            if model.scriptFitsViewport { Rectangle() }
                            else { LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.92), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom) }
                        }
                }
            }
        }
    }
    private var interaction: FrameInteraction {
        FrameInteraction(menu: menu, onStart: onStart, onChange: onChange, onEnd: onEnd,
                         onScroll: kind == .prompter ? { model.manualScroll($0) } : nil)
    }
    @ViewBuilder private var closeButton: some View {
        if hovering {
            Button(action: hide) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 22, height: 22) }
                .buttonStyle(.plain).background(.black.opacity(0.65), in: Circle())
                .padding(15).help(kind == .prompter ? "Скрыть суфлёр · ⌘⇧T" : "Скрыть превью · ⌘⇧P")
                .accessibilityLabel(kind == .prompter ? "Скрыть суфлёр" : "Скрыть превью")
        }
    }
    @ViewBuilder private var messages: some View {
        if kind == .prompter && !model.hasScript && !model.phase.busy {
            VStack(spacing: 12) {
                Text("Ваш текст — рядом с камерой").font(.headline)
                Button("Добавить текст") { model.present(.script) }.disabled(model.phase.busy)
                Text("Размер окна — за края и углы").font(.caption).foregroundStyle(.secondary)
            }.padding(24)
        }
        if case .countdown(let count) = model.phase {
            Text("\(count)").font(.system(size: kind == .prompter ? 64 : 36, weight: .medium, design: .rounded))
                .padding(18).background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 14))
                .allowsHitTesting(false)
        }
    }
    @ViewBuilder var recordingIndicator: some View {
        if model.phase == .preparing || model.phase == .starting || model.phase == .recording {
            let recording = model.phase == .recording
            let title = recording ? "Запись" : "Подготовка"
            let icon = Image(systemName: recording ? "record.circle.fill" : "hourglass")
                .foregroundStyle(recording ? Color.red : .yellow)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) { icon; Text(title) }.fixedSize()
                HStack(spacing: 3) { icon; Text(recording ? "REC" : "Ждём") }.fixedSize()
                icon
            }
            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 4).frame(height: 14)
            .background(.black.opacity(0.85), in: Capsule())
            .padding(.horizontal, 2)
            .padding(.bottom, kind == .prompter ? 0 : 3)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(recording ? "Идёт запись" : "Подготовка к записи")
        }
    }
    private func hide() {
        if kind == .prompter { model.setPrompterVisible(false) }
        else { model.setPreviewVisible(false) }
    }
    private func appearance() { model.onShowControls?(); model.appearanceOpen = true }
    private var menu: [FrameMenuAction] {
        var actions = [FrameMenuAction(title: "Показать пульт", action: { model.onShowControls?() })]
        if kind == .prompter {
            actions += [
                FrameMenuAction(title: "Изменить текст…", enabled: !model.phase.busy, action: { model.present(.script) }),
                FrameMenuAction(title: "Уменьшить шрифт", enabled: model.settings.layout.fontSize > 14, action: { model.settings.layout.fontSize = max(14, model.settings.layout.fontSize - 2) }),
                FrameMenuAction(title: "Увеличить шрифт", enabled: model.settings.layout.fontSize < 64, action: { model.settings.layout.fontSize = min(64, model.settings.layout.fontSize + 2) }),
                FrameMenuAction(title: "Текст в начало", action: model.resetPrompter)
            ]
        }
        actions += [FrameMenuAction(title: "Размер текста и прозрачность…", action: appearance),
                    FrameMenuAction(title: "Собрать окна под камерой", action: model.arrangeWindows),
                    FrameMenuAction(title: kind == .prompter ? "Скрыть суфлёр" : "Скрыть превью", action: hide)]
        return actions
    }
}
