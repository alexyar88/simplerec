import SwiftUI
import AppKit
import SimpleRecCore

/// Recording, reading and window placement are separate tasks with a shared visual language.
struct ContentView: View {
    @ObservedObject var model: AppModel
    let delegate: AppDelegate
    @State private var deskHeight: CGFloat = 540
    private var contentHeight: CGFloat { min(deskHeight, max(320, model.controlsAvailableHeight - 70)) }

    var body: some View {
        ScrollView {
            desk.fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: DeskHeightKey.self, value: geometry.size.height)
                })
        }
        .onPreferenceChange(DeskHeightKey.self) { if abs(deskHeight - $0) > 0.5 { deskHeight = $0 } }
        .frame(width: 420, height: contentHeight)
        .background(DeskStyle.background)
        .preferredColorScheme(.dark).tint(DeskStyle.accent)
        .background(WindowBridge { window in
            delegate.install(window: window, model: model)
            delegate.resizeControls(contentHeight: contentHeight)
        })
        .onChange(of: contentHeight) { _, height in delegate.resizeControls(contentHeight: height) }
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
        .onChange(of: model.workspace.showPrompter) { _, _ in delegate.syncWindows() }
        .onChange(of: model.workspace.showPreview) { _, _ in delegate.syncWindows() }
        .onChange(of: model.workspace.prompterBackground) { _, _ in delegate.syncWindows() }
        .onChange(of: model.settings.recording.aspect) { _, _ in delegate.updatePreviewAspect() }
        .onChange(of: model.sheet) { _, _ in delegate.syncWindows() }
        .onChange(of: model.errorMessage) { _, _ in delegate.syncWindows() }
    }

    private var desk: some View {
        VStack(alignment: .leading, spacing: 12) {
            recording
            if model.lastFile != nil && !model.phase.busy { savedRecording }
            script
            windows
            if !model.recoveries.isEmpty && !model.phase.busy {
                Button { model.present(.recovery) } label: {
                    Label("Незавершённая запись · восстановить", systemImage: "arrow.counterclockwise.circle")
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain).foregroundStyle(.orange)
            }
            destination
        }.padding(16)
    }

    private var recording: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Запись", systemImage: "record.circle").font(.headline)
                Spacer()
                Button { model.present(.settings) } label: { Label("Настройки", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.borderless).font(.caption).disabled(model.phase.busy)
                    .help("Камера, микрофон и папка сохранения · ⌘,")
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(model.status).font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("recording-status")
                }
                if case .countdown(let count) = model.phase {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(count)").font(.system(size: 40, weight: .medium, design: .rounded)).monospacedDigit()
                        Text("до начала записи").font(.callout).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                } else if model.phase == .recording || model.phase == .finishing {
                    HStack(alignment: .firstTextBaseline) {
                        Text(AppModel.timeString(model.seconds))
                            .font(.system(size: 40, weight: .medium, design: .rounded)).monospacedDigit()
                            .accessibilityLabel("Длительность записи \(AppModel.timeString(model.seconds))")
                        Spacer()
                        Text(AppModel.sizeString(model.bytes)).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Text(model.recordingHint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.phase == .finishing, let progress = model.audioProcessingProgress {
                    ProgressView(value: progress).tint(DeskStyle.accent)
                        .accessibilityLabel("Обработка звука")
                        .accessibilityValue("\(Int(progress * 100)) процентов")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)

            Button(action: model.performPrimaryAction) {
                HStack(spacing: 10) {
                    if model.primaryDisabled { ProgressView().controlSize(.small) }
                    else { Image(systemName: primaryIcon).font(.system(size: 16, weight: .semibold)) }
                    Text(model.primaryTitle).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text(isCountingDown ? "esc" : "⌘↵")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityHidden(true)
                }.frame(maxWidth: .infinity).frame(height: 24)
            }.buttonStyle(RecordActionStyle(color: actionColor))
                .disabled(model.primaryDisabled).help("\(model.primaryTitle) · ⌘Enter")
                .accessibilityIdentifier("primary-record-action")

            if !model.phase.busy {
                VStack(spacing: 8) {
                    if model.recordingResolution != nil {
                        HStack {
                            Text("Готовый MP4").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text(model.recordingResolutionLabel).font(.system(size: 10)).foregroundStyle(.secondary)
                                .help("Разрешение готового MP4. Поворот и приближение — в настройках.")
                        }
                    }
                    Picker("Формат видео", selection: Binding(get: { model.settings.recording.aspect }, set: model.selectAspect)) {
                        Text("Вертикально · 9:16").tag(VideoAspect.portrait)
                        Text("Горизонтально · 16:9").tag(VideoAspect.landscape)
                    }.pickerStyle(.segmented).labelsHidden().disabled(model.connecting)
                }
                VStack(alignment: .leading, spacing: 7) {
                    deviceLabel(model.cameraName, icon: "video")
                    deviceLabel(model.microphoneName, icon: model.settings.recording.includeAudio ? "mic" : "mic.slash")
                        .foregroundStyle(model.settings.recording.includeAudio ? Color.secondary : .orange)
                }.font(.caption).foregroundStyle(.secondary)
            }
            if model.connected {
                HStack(spacing: 14) {
                    AudioMeter(meter: model.audioMeter, enabled: model.settings.recording.includeAudio)
                    if !model.phase.busy {
                        Button("Выключить", action: model.disconnect)
                            .buttonStyle(.borderless).font(.caption).disabled(model.connecting)
                            .help("Выключить камеру и микрофон")
                            .accessibilityLabel("Выключить камеру и микрофон")
                    }
                }
            }
            if model.phase == .recording && model.droppedFrames > 0 {
                Label("Пропущено кадров: \(model.droppedFrames)", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }.deskCard()
    }

    private var script: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Суфлёр", systemImage: "text.alignleft").font(.headline)
                Spacer()
                if model.hasScript {
                    Button("Изменить текст") { model.present(.script) }
                        .buttonStyle(.borderless).font(.caption).disabled(model.phase.busy)
                        .help("Редактировать сценарий · ⌘E")
                } else { Text("По желанию").font(.caption).foregroundStyle(.secondary) }
            }
            if model.hasScript {
                VStack(spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(model.scriptSummary).foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Text(model.scriptPositionLabel).foregroundStyle(model.playing ? DeskStyle.accent : Color.secondary)
                    }.font(.caption).monospacedDigit()
                    if !model.scriptFitsViewport {
                        ProgressView(value: model.scriptProgress).tint(DeskStyle.accent).controlSize(.small).frame(height: 4)
                            .accessibilityLabel("Прогресс текста")
                            .accessibilityValue("\(Int(model.scriptProgress * 100)) процентов")
                    }
                }
                HStack(spacing: 8) {
                    if model.settings.autoScroll || model.scriptFitsViewport {
                        Button(action: model.togglePrompter) {
                            Label(model.prompterTitle,
                                  systemImage: model.scriptFitsViewport ? "checkmark" : (model.playing ? "pause.fill" : "play.fill"))
                                .frame(maxWidth: .infinity)
                        }.disabled(!model.canPlayPrompter)
                            .help(model.scriptFitsViewport ? "Текст помещается целиком и останется неподвижным." : "Прокрутка и пауза текста · Пробел")
                    } else {
                        Text("Листайте колёсиком, трекпадом или ↑ ↓")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button(action: model.resetPrompter) { Image(systemName: "backward.end.fill").frame(width: 24) }
                        .disabled(!model.canControlPrompter || model.scrollOffset < 1)
                        .accessibilityLabel("Вернуть текст в начало")
                        .help(model.phase == .recording ? "В начало · запись продолжится" : "Вернуть текст в начало")
                }.controlSize(.large)
                if !model.scriptFitsViewport {
                    HStack(spacing: 10) {
                        Toggle("Автопрокрутка", isOn: $model.settings.autoScroll)
                            .toggleStyle(.switch).controlSize(.small).fixedSize()
                            .help("Выключите, чтобы начать запись с выбранной строки и листать вручную.")
                        Slider(value: Binding(get: { model.settings.speed }, set: { model.settings.speed = ($0 / 5).rounded() * 5 }), in: 40...260)
                            .controlSize(.small)
                            .disabled(!model.settings.autoScroll)
                            .accessibilityLabel("Темп суфлёра, слов в минуту")
                            .accessibilityValue("\(Int(model.settings.speed))")
                        Text("\(Int(model.settings.speed)) слов/мин").monospacedDigit().frame(width: 82, alignment: .trailing)
                            .disabled(!model.settings.autoScroll)
                    }.font(.caption)
                }
            } else {
                Text("Читайте сценарий рядом с камерой или записывайте своими словами.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { model.present(.script) } label: { Label("Добавить текст", systemImage: "plus") }
                    .disabled(model.phase.busy).controlSize(.large)
            }
        }.deskCard()
    }

    private var windows: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text("Окна").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                windowToggle("Суфлёр", icon: "text.alignleft", shown: model.workspace.showPrompter) { model.setPrompterVisible(!model.workspace.showPrompter) }
                windowToggle("Превью", icon: "video", shown: model.workspace.showPreview) { model.setPreviewVisible(!model.workspace.showPreview) }
            }
            HStack {
                Button { model.appearanceOpen.toggle() } label: { Label("Вид окон", systemImage: "paintpalette") }
                    .popover(isPresented: $model.appearanceOpen) { ReadingAppearanceView(model: model) }
                    .help("Размер текста и прозрачность")
                Spacer()
                Button("Собрать под камерой", action: model.arrangeWindows)
                    .help("Вернуть все окна на экран и расположить у камеры")
            }.buttonStyle(.borderless).font(.caption)
        }.padding(.horizontal, 2).padding(.vertical, 4)
    }

    private var savedRecording: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: model.savedFileWasInterrupted ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 22)).foregroundStyle(model.savedFileWasInterrupted ? Color.orange : DeskStyle.success)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(model.savedFileMessage).font(.callout.weight(.semibold))
                    Spacer(minLength: 4)
                    Text(model.savedFileDetails).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Text(model.lastFile?.lastPathComponent ?? "").font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(model.lastFile?.path ?? "")
                if let warning = model.savedAudioWarning {
                    Text(warning).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 16) {
                    Button(action: model.openRecording) { Label("Смотреть", systemImage: "play.circle") }
                    Button("В Finder", action: model.revealRecording)
                }.buttonStyle(.borderless).font(.caption)
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background((model.savedFileWasInterrupted ? Color.orange : DeskStyle.success).opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder((model.savedFileWasInterrupted ? Color.orange : DeskStyle.success).opacity(0.18)))
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider().overlay(.white.opacity(0.03))
            HStack(spacing: 10) {
                Button(action: model.revealFolder) {
                    Label("Видео → \(model.folder.lastPathComponent)", systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.borderless).help(model.settings.folderPath)
                    .accessibilityLabel("Открыть папку с видео: \(model.settings.folderPath)")
                Spacer(minLength: 0)
                Menu {
                    Button("Горячие клавиши…") { model.present(.shortcuts) }.disabled(model.phase.busy)
                    Button("Восстановить запись…") { model.present(.recovery) }.disabled(model.phase.busy)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).frame(width: 24).accessibilityLabel("Дополнительные действия")
            }.font(.caption)
        }
    }

    private func deviceLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 15).accessibilityHidden(true)
            Text(title).lineLimit(1).truncationMode(.middle).help(title)
        }.accessibilityElement(children: .combine)
    }

    private func windowToggle(_ title: String, icon: String, shown: Bool, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { shown }, set: { _ in action() })) { Label(title, systemImage: icon) }
            .toggleStyle(WindowToggleStyle()).font(.caption)
            .help(shown ? "Скрыть окно «\(title)»" : "Показать окно «\(title)»")
            .accessibilityValue(shown ? "Показано" : "Скрыто")
    }
    private var isCountingDown: Bool { if case .countdown = model.phase { return true }; return false }
    private var actionColor: Color {
        if model.phase == .recording || model.phase == .starting { return DeskStyle.record }
        if isCountingDown { return Color(white: 0.29) }
        return DeskStyle.action
    }
    private var statusColor: Color {
        if model.phase == .recording { return DeskStyle.record }
        if model.phase.busy || model.connecting { return .orange }
        return model.connected ? DeskStyle.success : Color.secondary
    }
    private var primaryIcon: String {
        switch model.phase {
        case .recording, .starting: return "stop.fill"
        case .countdown: return "xmark"
        default: return model.connected ? "record.circle" : "video"
        }
    }
}

private struct DeskHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 540
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
