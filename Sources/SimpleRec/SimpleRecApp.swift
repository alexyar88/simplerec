import SwiftUI
import AppKit

@main
struct SimpleRecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        Window("SimpleRec", id: "main") {
            ContentView(model: model, delegate: delegate)
                .onAppear {
                    delegate.model = model
                }
        }
        .defaultSize(width: 420, height: 540)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Настройки записи…") { model.present(.settings) }
                    .keyboardShortcut(",").disabled(model.phase.busy || model.sheet != nil)
            }
            CommandGroup(replacing: .newItem) {
                Button("Редактировать текст…") { model.present(.script) }
                    .keyboardShortcut("e").disabled(model.phase.busy || model.sheet != nil)
                Button("Открыть текст из файла…", action: model.importScript)
                    .keyboardShortcut("o").disabled(model.phase.busy || model.sheet != nil)
                Button("Сохранить копию текста…", action: model.saveScript)
                    .keyboardShortcut("s").disabled(model.phase.busy || !model.hasScript || model.sheet != nil)
            }
            CommandMenu("Запись") {
                Button(model.primaryTitle, action: model.performPrimaryAction)
                    .disabled(model.primaryDisabled || model.sheet != nil)
                Button(model.prompterTitle, action: model.togglePrompter)
                    .disabled(!model.canScrollPrompter || model.sheet != nil)
                Button("Вернуть текст в начало", action: model.resetPrompter)
                    .disabled(!model.canControlPrompter || model.sheet != nil)
                Divider()
                Button("Показать сохранённое видео", action: model.revealRecording).disabled(model.lastFile == nil)
                Button("Открыть папку", action: model.revealFolder)
                Divider()
                Button("Восстановить незавершённую запись…") { model.present(.recovery) }
                    .disabled(model.phase.busy || model.sheet != nil)
            }
            CommandGroup(after: .windowArrangement) {
                Button("Суфлёр") { delegate.focusPanel(.prompter) }
                Button("Превью") { delegate.focusPanel(.preview) }
                Button("Пульт записи") { delegate.showControls() }
                Divider()
                Button(model.workspace.showPrompter ? "Скрыть суфлёр" : "Показать суфлёр") { model.workspace.showPrompter.toggle() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button(model.workspace.showPreview ? "Скрыть превью" : "Показать превью") { model.workspace.showPreview.toggle() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Собрать окна под камерой", action: model.arrangeWindows)
            }
            CommandGroup(replacing: .help) {
                Button("Горячие клавиши SimpleRec…") { model.present(.shortcuts) }.disabled(model.phase.busy)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var mainWindow: NSWindow?
    var model: AppModel?
    private var previewPanel: OverlayPanel?
    private var prompterPanel: OverlayPanel?
    private var waitingToQuit = false
    private var interactionStart: [OverlayKind: (frame: CGRect, bounds: CGRect)] = [:]
    private var screenObserver: Any?

    func install(window: NSWindow, model: AppModel) {
        guard mainWindow !== window else { return }
        mainWindow = window; self.model = model
        window.identifier = NSUserInterfaceItemIdentifier("simplerec-main")
        window.title = "SimpleRec — запись"
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        window.collectionBehavior.remove(.fullScreenPrimary)
        model.onShowControls = { [weak self] in self?.showControls() }
        model.onArrangeWindows = { [weak self] in self?.arrangeWindows() }
        model.onSafeToQuit = { [weak self] saved in
            guard let self, self.waitingToQuit else { return }
            self.waitingToQuit = false
            NSApp.reply(toApplicationShouldTerminate: saved)
        }
        let bounds = window.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        model.controlsAvailableHeight = bounds.height
        let saved = model.workspace.controlsFrame?.rect
        let origin = saved?.origin ?? CGPoint(x: bounds.maxX - window.frame.width - 24, y: bounds.minY + 24)
        let controlFrame = WindowPlacement.fitted(CGRect(origin: origin, size: window.frame.size), screens: NSScreen.screens.map(\.visibleFrame), minimum: window.frame.size)
        window.setFrameOrigin(controlFrame.origin)
        previewPanel = makePanel(.preview)
        prompterPanel = makePanel(.prompter)
        restorePanels()
        syncWindows()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitWindowsToScreens() }
        }
    }
    func showControls() {
        mainWindow?.deminiaturize(nil)
        mainWindow?.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func resizeControls(contentHeight: CGFloat) {
        guard let window = mainWindow else { return }
        let size = window.frameRect(forContentRect: CGRect(x: 0, y: 0, width: 420, height: contentHeight)).size
        guard abs(window.frame.height - size.height) > 0.5 else { return }
        let rect = CGRect(x: window.frame.minX, y: window.frame.maxY - size.height, width: size.width, height: size.height)
        window.setFrame(WindowPlacement.fitted(rect, screens: screenFrames, minimum: size), display: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControls(); syncWindows(); return true
    }
    private func makePanel(_ kind: OverlayKind) -> OverlayPanel {
        let panel = OverlayPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.delegate = self
        panel.identifier = NSUserInterfaceItemIdentifier(kind == .preview ? "simplerec-preview" : "simplerec-prompter")
        panel.title = kind == .preview ? "Превью SimpleRec" : "Суфлёр SimpleRec"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .clear; panel.isOpaque = false
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.isRestorable = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.isExcludedFromWindowsMenu = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .participatesInCycle]
        let host = NSHostingView(rootView: OverlayContent(model: model!, kind: kind,
            onStart: { [weak self] region in self?.beginInteraction(kind, region: region) },
            onChange: { [weak self] region, delta in self?.changePanel(kind, region: region, delta: delta) },
            onEnd: { [weak self] in self?.endInteraction(kind) }))
        // Panel geometry is controlled by the drag and the saved workspace frame.
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = host
        return panel
    }
    private func panel(_ kind: OverlayKind) -> OverlayPanel? { kind == .preview ? previewPanel : prompterPanel }
    func focusPanel(_ kind: OverlayKind) {
        if kind == .prompter { model?.setPrompterVisible(true) }
        else { model?.setPreviewVisible(true) }
        syncWindows()
        panel(kind)?.makeKeyAndOrderFront(nil)
    }
    private var screenFrames: [CGRect] { NSScreen.screens.map(\.visibleFrame) }
    private var readingScreen: CGRect { (mainWindow?.screen ?? NSScreen.main)!.visibleFrame }
    private func defaultFrames() -> (preview: CGRect, prompter: CGRect) {
        let bounds = readingScreen, ratio = model!.settings.recording.aspect.ratio
        let height: CGFloat = ratio > 1 ? 110 : 140
        let preview = CGRect(x: bounds.midX - height * ratio / 2, y: bounds.maxY - height - 8, width: height * ratio, height: height)
        let textWidth = min(480, bounds.width - 40), textHeight = min(360, bounds.height - height - 64)
        let prompter = CGRect(x: bounds.midX - textWidth / 2, y: preview.minY - 12 - textHeight, width: textWidth, height: textHeight)
        return (preview, prompter)
    }
    private func restorePanels() {
        guard let model else { return }
        let defaults = defaultFrames()
        let text = WindowPlacement.fitted(model.workspace.prompterFrame?.rect ?? defaults.prompter, screens: screenFrames, minimum: CGSize(width: 240, height: 120))
        let preview = WindowPlacement.fitted(model.workspace.previewFrame?.rect ?? defaults.preview, screens: screenFrames,
            minimum: CGSize(width: 48 * model.settings.recording.aspect.ratio, height: 48), aspect: model.settings.recording.aspect.ratio)
        prompterPanel?.setFrame(text, display: false)
        previewPanel?.setFrame(preview, display: false)
    }
    func syncWindows() {
        guard let model else { return }
        // Sheets remain unobstructed even when a floating window was placed over the controls.
        let visible = model.sheet == nil && model.errorMessage == nil
        if model.workspace.showPreview && visible { previewPanel?.orderFront(nil) }
        else { previewPanel?.orderOut(nil) }
        if model.workspace.showPrompter && visible { prompterPanel?.orderFront(nil) }
        else { prompterPanel?.orderOut(nil) }
        previewPanel?.alphaValue = min(1, max(0.15, model.workspace.previewOpacity))
        prompterPanel?.hasShadow = model.workspace.prompterBackground > 0.05
    }
    func updatePreviewAspect() {
        guard let model, let panel = previewPanel else { return }
        let ratio = model.settings.recording.aspect.ratio
        let old = panel.frame
        let desired = CGRect(x: old.midX - old.height * ratio / 2, y: old.minY, width: old.height * ratio, height: old.height)
        panel.setFrame(WindowPlacement.fitted(desired, screens: screenFrames, minimum: CGSize(width: 48 * ratio, height: 48), aspect: ratio), display: true)
        savePanel(.preview)
    }
    func arrangeWindows() {
        guard let model else { return }
        model.workspace.showPreview = true; model.workspace.showPrompter = true
        let frames = defaultFrames()
        previewPanel?.setFrame(frames.preview, display: true)
        prompterPanel?.setFrame(frames.prompter, display: true)
        savePanel(.preview); savePanel(.prompter)
        if let window = mainWindow {
            window.setFrameOrigin(CGPoint(x: readingScreen.maxX - window.frame.width - 24, y: readingScreen.minY + 24))
        }
        syncWindows()
    }
    private func beginInteraction(_ kind: OverlayKind, region: FrameRegion) {
        guard let panel = panel(kind) else { return }
        let desktop = screenFrames.reduce(CGRect.null) { $0.union($1) }
        guard !desktop.isNull else { return }
        let screen = panel.screen?.visibleFrame ?? desktop
        // A move can cross displays. An in-screen resize uses that display's actual available space.
        let visible = region == .move || !screen.contains(panel.frame) ? desktop : screen
        interactionStart[kind] = (
            CGRect(x: panel.frame.minX, y: -panel.frame.maxY, width: panel.frame.width, height: panel.frame.height),
            CGRect(x: visible.minX, y: -visible.maxY, width: visible.width, height: visible.height)
        )
    }
    private func changePanel(_ kind: OverlayKind, region: FrameRegion, delta: CGSize) {
        guard let model, let panel = panel(kind), let start = interactionStart[kind] else { return }
        let ratio = kind == .preview ? model.settings.recording.aspect.ratio : nil
        let minimum = ratio.map { CGSize(width: 48 * $0, height: 48) } ?? CGSize(width: 240, height: 120)
        let rect = FrameTransform.apply(start: start.frame, delta: delta, region: region, bounds: start.bounds,
                                        minimum: minimum, maximum: start.bounds.size, aspect: ratio)
        panel.setFrame(CGRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height), display: true)
    }
    private func endInteraction(_ kind: OverlayKind) {
        interactionStart[kind] = nil
        savePanel(kind)
    }
    private func savePanel(_ kind: OverlayKind) {
        guard let panel = panel(kind), let model else { return }
        if kind == .preview { model.workspace.previewFrame = SavedWindowFrame(panel.frame) }
        else { model.workspace.prompterFrame = SavedWindowFrame(panel.frame) }
    }
    private func fitWindowsToScreens() {
        restorePanels()
        if let window = mainWindow {
            model?.controlsAvailableHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
            window.setFrameOrigin(WindowPlacement.fitted(window.frame, screens: screenFrames, minimum: window.frame.size).origin)
        }
        savePanel(.preview); savePanel(.prompter)
    }
    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        model?.workspace.controlsFrame = SavedWindowFrame(window.frame)
    }
    func windowDidChangeScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        model?.controlsAvailableHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
    }
    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        // SwiftUI grows the content when a result card appears. Keep the title and
        // recording action reachable even if the desk was placed near a screen edge.
        let fitted = WindowPlacement.fitted(window.frame, screens: screenFrames, minimum: window.frame.size)
        if fitted.origin != window.frame.origin { window.setFrameOrigin(fitted.origin) }
    }
    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    }
    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        window.level = .normal
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === prompterPanel { model?.setPrompterVisible(false); sender.orderOut(nil); return false }
        if sender === previewPanel { model?.setPreviewVisible(false); sender.orderOut(nil); return false }
        if sender === mainWindow { NSApp.terminate(nil); return false }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.flushSettings()
        guard model.phase.busy || model.recoveringID != nil else { return .terminateNow }
        if model.recoveringID != nil {
            let alert = NSAlert()
            alert.messageText = "Идёт восстановление записи"
            alert.informativeText = "Дождитесь завершения, чтобы сохранить восстановленный MP4."
            alert.runModal()
            return .terminateCancel
        }
        if case .countdown = model.phase { model.cancelCountdown(); return .terminateNow }
        if model.phase == .preparing { model.cancelCountdown(); return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Завершить запись и выйти?"
        alert.informativeText = "SimpleRec сначала завершит и проверит MP4."
        alert.addButton(withTitle: "Остановить и сохранить")
        alert.addButton(withTitle: "Продолжить работу")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        waitingToQuit = true
        if model.phase != .finishing { model.toggleRecording() }
        return .terminateLater
    }
}

struct WindowBridge: NSViewRepresentable {
    let resolved: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView { Probe(resolved: resolved) }
    func updateNSView(_ view: NSView, context: Context) {}
    final class Probe: NSView {
        let resolved: (NSWindow) -> Void
        init(resolved: @escaping (NSWindow) -> Void) { self.resolved = resolved; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { DispatchQueue.main.async { self.resolved(window) } }
        }
    }
}
