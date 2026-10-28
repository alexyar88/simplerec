import SwiftUI
import AppKit
import SimpleRecCore

/// A small recording desk. The camera and script live in independent windows.
struct ContentView: View {
    @ObservedObject var model: AppModel
    let delegate: AppDelegate

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            status
            Button(action: model.performPrimaryAction) {
                HStack(spacing: 10) {
                    if model.primaryDisabled { ProgressView().controlSize(.small) }
                    else { Image(systemName: primaryIcon) }
                    Text(model.primaryTitle).fontWeight(.semibold)
                }.frame(maxWidth: .infinity, minHeight: 32)
            }.buttonStyle(.borderedProminent).controlSize(.large)
                .tint(model.connected || model.phase.busy ? .red : .purple)
                .disabled(model.primaryDisabled).help("\(model.primaryTitle) · ⌘Enter")
                .accessibilityIdentifier("primary-record-action")
            HStack {
                Picker("Формат видео", selection: $model.settings.recording.aspect) {
                    Text("9:16").tag(VideoAspect.portrait)
                    Text("16:9").tag(VideoAspect.landscape)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 150).disabled(model.phase.busy)
                Spacer()
                Button { model.present(.settings) } label: { Label("Настройки", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.borderless).disabled(model.phase.busy)
                    .help("Камера, микрофон и папка сохранения · ⌘,")
            }
            Divider()
            HStack(spacing: 10) {
                windowToggle("Суфлёр", icon: "text.alignleft", shown: model.workspace.showPrompter, action: { model.setPrompterVisible(!model.workspace.showPrompter) })
                windowToggle("Превью", icon: "video", shown: model.workspace.showPreview, action: { model.setPreviewVisible(!model.workspace.showPreview) })
                Spacer(minLength: 0)
                Button { model.appearanceOpen.toggle() } label: { Image(systemName: "paintpalette") }
                    .help("Вид окон: размер текста и прозрачность").accessibilityLabel("Вид окон")
                    .popover(isPresented: $model.appearanceOpen) { ReadingAppearanceView(model: model) }
            }
            HStack {
                Button { model.present(.script) } label: { Label(model.hasScript ? "Изменить текст" : "Добавить текст", systemImage: "square.and.pencil") }
                    .buttonStyle(.borderless).disabled(model.phase.busy)
                Spacer()
                if model.hasScript { Text("\(model.wordCount) слов · \(model.scriptDuration)").font(.caption).foregroundStyle(.secondary) }
            }
            HStack(spacing: 12) {
                Button(action: model.resetPrompter) { Image(systemName: "backward.end.fill") }
                    .help("Текст в начало").accessibilityLabel("Текст в начало")
                    .disabled(!model.canControlPrompter || model.scrollOffset < 1)
                Button(action: model.togglePrompter) {
                    Label(model.prompterTitle, systemImage: model.playing ? "pause.fill" : "play.fill").frame(minWidth: 120)
                }.disabled(!model.canControlPrompter).help("Прокрутка и пауза текста · Пробел")
                Spacer(minLength: 0)
                Text("\(Int(model.settings.speed)) слов/мин").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { model.settings.speed }, set: { model.settings.speed = ($0 / 5).rounded() * 5 }), in: 40...260)
                .accessibilityLabel("Темп суфлёра, слов в минуту").disabled(!model.hasScript)
            if !model.recoveries.isEmpty && !model.phase.busy {
                Button { model.present(.recovery) } label: { Label("Восстановить незавершённую запись…", systemImage: "exclamationmark.circle") }
                    .buttonStyle(.borderless).foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Button(action: model.revealFolder) { Label("Папка с видео", systemImage: "folder") }
                    .buttonStyle(.borderless).help(model.settings.folderPath)
                Spacer()
                Menu {
                    Button("Собрать окна под камерой", action: model.arrangeWindows)
                    Button("Горячие клавиши…") { model.present(.shortcuts) }.disabled(model.phase.busy)
                    Button("Восстановить запись…") { model.present(.recovery) }.disabled(model.phase.busy)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).frame(width: 24).accessibilityLabel("Дополнительные действия")
            }.font(.caption)
        }.padding(20).frame(width: 380)
            .background(Color(red: 0.12, green: 0.13, blue: 0.15))
            .preferredColorScheme(.dark).tint(.purple)
            .background(WindowBridge { window in delegate.install(window: window, model: model) })
            .sheet(item: $model.sheet, onDismiss: model.flushSettings) { sheet in
                Group {
                    switch sheet {
                    case .script: ScriptEditorSheet(model: model)
                    case .settings: RecordingSettingsSheet(model: model)
                    case .shortcuts: ShortcutsSheet(model: model)
                    case .recovery: RecoveryView(model: model)
                    }
                }.preferredColorScheme(.dark)
            }
            .modifier(RecordingErrorAlert(model: model))
            .onChange(of: model.settings.microphoneID) { _, _ in model.deviceChanged() }
            .onChange(of: model.settings.recording.includeAudio) { _, _ in model.deviceChanged() }
            .onChange(of: model.workspace.showPrompter) { _, _ in delegate.syncWindows() }
            .onChange(of: model.workspace.showPreview) { _, _ in delegate.syncWindows() }
            .onChange(of: model.workspace.previewOpacity) { _, _ in delegate.syncWindows() }
            .onChange(of: model.workspace.prompterBackground) { _, _ in delegate.syncWindows() }
            .onChange(of: model.settings.recording.aspect) { _, _ in delegate.updatePreviewAspect() }
            .onChange(of: model.sheet) { _, _ in delegate.syncWindows() }
            .onChange(of: model.errorMessage) { _, _ in delegate.syncWindows() }
    }

    private func windowToggle(_ title: String, icon: String, shown: Bool, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { shown }, set: { _ in action() })) { Label(title, systemImage: icon).frame(minWidth: 86) }
            .toggleStyle(.button).tint(.purple)
            .help(shown ? "Скрыть окно «\(title)»" : "Показать окно «\(title)»")
            .accessibilityValue(shown ? "Показано" : "Скрыто")
    }
    private var status: some View {
        HStack(spacing: 10) {
            Circle().fill(model.phase == .recording ? Color.red : (model.connected ? .green : .gray)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.phase == .idle && model.lastFile != nil && !model.playing ? "Видео сохранено" : model.status)
                    .font(.callout).lineLimit(2)
                if model.phase == .idle, model.lastFile != nil, !model.playing {
                    Button("Показать в Finder", action: model.revealRecording).buttonStyle(.link).font(.caption)
                }
                if model.phase == .recording { Text("\(AppModel.sizeString(model.bytes)) · MP4").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if model.phase.busy {
                Text(AppModel.timeString(model.seconds)).font(.system(size: 22, weight: .medium, design: .rounded)).monospacedDigit()
            } else if model.connected {
                AudioMeter(level: model.audioLevel, enabled: model.settings.recording.includeAudio, compact: true).frame(width: 88)
            }
            if model.phase == .recording && model.droppedFrames > 0 {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    .help("Пропущено кадров: \(model.droppedFrames)")
            }
        }.frame(minHeight: 38)
    }
    private var primaryIcon: String {
        switch model.phase {
        case .recording, .starting: return "stop.fill"
        case .countdown: return "xmark"
        default: return model.connected ? "record.circle" : "video"
        }
    }
}
