import SwiftUI
import AppKit
import SimpleRecCore

struct ScriptEditorSheet: View {
    @ObservedObject var model: AppModel
    @FocusState private var editing: Bool
    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Текст для записи", subtitle: "Вставьте свой сценарий. Изменения сохраняются автоматически.") { model.sheet = nil }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $model.settings.script)
                    .font(.system(size: 18)).lineSpacing(7)
                    .scrollContentBackground(.hidden).focused($editing)
                    .padding(12).accessibilityLabel("Текст сценария")
                if model.settings.script.isEmpty {
                    Text("Начните писать или вставьте текст через ⌘V…")
                        .font(.system(size: 18)).foregroundStyle(.tertiary)
                        .padding(.leading, 17).padding(.top, 12).allowsHitTesting(false)
                }
            }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
                .padding(.horizontal, 24)
            HStack {
                Text(model.hasScript ? model.scriptSummary : "Можно оставить пустым и записывать без суфлёра")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Открыть .txt…", action: model.importScript)
            }.padding(.horizontal, 24).padding(.top, 14)
            HStack {
                Text("Заметки в [скобках] будут приглушены.").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Text("⌘Z — отменить изменение").font(.caption).foregroundStyle(.tertiary)
            }.padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 24)
        }.frame(width: 650, height: 610).tint(DeskStyle.accent)
            .onAppear { editing = true }
            .onExitCommand { model.sheet = nil }
            .modifier(RecordingErrorAlert(model: model, isSheet: true))
    }
}

struct ReadingAppearanceView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Вид окон").font(.headline)
                Spacer()
                Button { model.appearanceOpen = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Закрыть настройки вида")
            }
            ValueSlider(title: "Размер текста", value: $model.settings.layout.fontSize,
                        range: 14...64, valueText: "\(Int(model.settings.layout.fontSize))")
            ValueSlider(title: "Прозрачность фона суфлёра", value: Binding(
                get: { 1 - model.workspace.prompterBackground }, set: { model.workspace.prompterBackground = 1 - $0 }),
                range: 0...1, valueText: "\(Int(((1 - model.workspace.prompterBackground) * 100).rounded()))%")
            Text("Буквы остаются яркими. При 100% виден только текст и тонкая рамка.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            ValueSlider(title: "Прозрачность превью", value: Binding(
                get: { 1 - model.workspace.previewOpacity }, set: { model.workspace.previewOpacity = 1 - $0 }),
                range: 0...0.85, valueText: "\(Int(((1 - model.workspace.previewOpacity) * 100).rounded()))%")
            Divider()
            Text("Перетаскивайте окна за содержимое. Меняйте размер за любой край или угол.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Собрать окна под камерой", action: model.arrangeWindows).frame(maxWidth: .infinity)
        }.padding(20).frame(width: 320).preferredColorScheme(.dark).tint(DeskStyle.accent)
    }
}

struct RecordingSettingsSheet: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Настройки записи", subtitle: "Изменения сохраняются автоматически.") { model.sheet = nil }
            TabView {
                cameraSettings.tabItem { Label("Камера и звук", systemImage: "video") }
                fileSettings.tabItem { Label("Файл и папка", systemImage: "folder") }
            }.padding(.horizontal, 20).padding(.bottom, 20)
        }.frame(width: 650, height: 640).tint(DeskStyle.accent)
            .onExitCommand { model.sheet = nil }
            .modifier(RecordingErrorAlert(model: model, isSheet: true))
    }

    private var cameraSettings: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 20) {
                    CameraImage(model: model).frame(width: 210, height: 174)
                        .background(.black, in: RoundedRectangle(cornerRadius: 10))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.connected ? "Так будет выглядеть видео" : "Проверьте кадр перед записью")
                            .font(.callout.weight(.medium))
                        Button(model.connected ? "Выключить камеру" : "Включить камеру") {
                            model.connected ? model.disconnect() : model.connect()
                        }.disabled(model.connecting)
                        if model.connecting { ProgressView().controlSize(.small) }
                        else if model.connected { AudioMeter(meter: model.audioMeter, enabled: model.settings.recording.includeAudio) }
                        HStack(spacing: 8) {
                            Button(action: model.rotateCamera) { Label("Повернуть", systemImage: "rotate.right") }
                                .help("На 90° по часовой стрелке. Сейчас: \(model.settings.recording.rotation.rawValue)°")
                                .accessibilityLabel("Повернуть камеру на 90 градусов")
                            Text("\(model.settings.recording.rotation.rawValue)°").font(.caption).foregroundStyle(.secondary)
                        }.disabled(model.settings.cameraID.isEmpty || model.connecting)
                        Toggle(isOn: Binding(get: { model.settings.recording.mirrorOutput }, set: { _ in model.mirrorCamera() })) {
                            Label("Зеркально", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        }.toggleStyle(.button)
                            .help("Отражает и превью, и готовое видео")
                            .disabled(model.settings.cameraID.isEmpty || model.connecting)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.vertical, 4)
                Picker("Камера", selection: Binding(get: { model.settings.cameraID }, set: model.selectCamera)) {
                    if model.cameras.isEmpty { Text("Нет подключённой камеры").tag("") }
                    ForEach(model.cameras) { Text($0.name).tag($0.id) }
                }.disabled(model.connecting)
                Toggle("Сетка третей в превью", isOn: $model.workspace.showPreviewGrid)
                Toggle("Записывать звук", isOn: $model.settings.recording.includeAudio).disabled(model.connecting)
                if model.settings.recording.includeAudio {
                    Picker("Микрофон", selection: $model.settings.microphoneID) {
                        if model.microphones.isEmpty { Text("Микрофон не найден").tag("") }
                        ForEach(model.microphones) { Text($0.name).tag($0.id) }
                    }.disabled(model.connecting)
                    Toggle("Выравнивать громкость голоса", isOn: $model.settings.recording.enhanceVoice)
                    Text("После остановки подготовим звук для публикации. Понадобится немного времени.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("Видео будет без звука", systemImage: "mic.slash").foregroundStyle(.orange).font(.callout)
                }
            }
            Section {
                DisclosureGroup("Кадрирование и приближение") {
                    VStack(spacing: 14) {
                        ValueSlider(title: "Сдвиг влево / вправо", value: $model.settings.recording.cropX, range: 0...1, valueText: "")
                        ValueSlider(title: "Сдвиг вниз / вверх", value: $model.settings.recording.cropY, range: 0...1, valueText: "")
                        ValueSlider(title: "Приближение", value: $model.settings.recording.zoom, range: 1...2,
                                    valueText: String(format: "%.1f×", model.settings.recording.zoom))
                        HStack {
                            Button("Сбросить кадр") { model.settings.recording.cropX = 0.5; model.settings.recording.cropY = 0.5; model.settings.recording.zoom = 1 }
                            Spacer()
                            if let size = model.recordingResolution {
                                Text("\(Int(size.width)) × \(Int(size.height))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text("Для каждой камеры поворот, отражение, сдвиг и приближение сохраняются отдельно в форматах 9:16 и 16:9.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 10)
                }
                Button("Обновить список устройств", action: model.refreshDevices).font(.caption).disabled(model.connecting)
            }
        }.formStyle(.grouped)
    }

    private var fileSettings: some View {
        Form {
            Section("Куда сохранять видео") {
                HStack {
                    Label(model.folder.lastPathComponent, systemImage: "folder")
                    Spacer()
                    Button("Изменить…", action: model.chooseFolder)
                    Button("Открыть", action: model.revealFolder)
                }
                Text(model.settings.folderPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("После остановки здесь появится готовый MP4. Каждая запись — отдельный файл.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Разрешение и сжатие") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Разрешение файла")
                        Spacer()
                        Text(model.recordingResolutionLabel).foregroundStyle(.secondary)
                    }
                    Text(model.recordingResolution == nil
                         ? "Включите камеру, чтобы увидеть точное разрешение."
                         : "Определяется камерой, поворотом, форматом кадра и приближением.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Сжатие видео", selection: $model.settings.recording.quality) {
                    ForEach(VideoQuality.allCases) { Text("\($0.title) · \($0.bitRate / 1_000_000) Мбит/с").tag($0) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Выше битрейт — меньше потерь деталей и больше файл. Режим сжатия не меняет разрешение.")
                    Text("Около \(model.estimatedSize) за 30 минут. Битрейт целевой; размер файла примерный.")
                }.font(.caption).foregroundStyle(.secondary)
                if model.freeBytes > 0 {
                    Text("На диске свободно \(AppModel.sizeString(model.freeBytes))").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Начало записи") {
                Picker("Отсчёт", selection: $model.settings.countdown) {
                    Text("Без отсчёта").tag(0); Text("3 секунды").tag(3)
                    Text("5 секунд").tag(5); Text("10 секунд").tag(10)
                }
                Text("После отсчёта начнётся запись. Текст прокручивается, только если не помещается целиком.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}

struct ShortcutsSheet: View {
    @ObservedObject var model: AppModel
    private let shortcuts = [
        ("Включить камеру / записать / сохранить", "⌘ Enter"),
        ("Прокрутка / пауза текста", "Пробел"),
        ("Предыдущий / следующий абзац", "↑ / ↓"),
        ("Медленнее / быстрее", "← / →"),
        ("Показать / скрыть превью", "⌘ ⇧ P"),
        ("Показать / скрыть суфлёр", "⌘ ⇧ T"),
        ("Редактировать текст", "⌘ E"),
        ("Настройки записи", "⌘ ,"),
        ("Отменить отсчёт / закрыть настройки", "Esc")
    ]
    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Горячие клавиши", subtitle: "Работают в пульте, суфлёре и превью SimpleRec.") { model.sheet = nil }
            VStack(spacing: 16) {
                ForEach(shortcuts, id: \.0) { title, keys in
                    HStack { Text(title); Spacer(); Text(keys).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary) }
                }
                Divider()
                Text("Пауза текста не останавливает запись видео.").font(.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 24).padding(.bottom, 26)
        }.frame(width: 590).tint(DeskStyle.accent).onExitCommand { model.sheet = nil }
    }
}

struct RecoveryView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Восстановить запись", subtitle: "Исходные данные останутся в папке.", canClose: model.recoveringID == nil) { model.sheet = nil }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Если запись прервалась, можно сохранить готовые фрагменты. Последние секунды могут отсутствовать.")
                        .font(.callout).foregroundStyle(.secondary)
                    if model.recoveries.isEmpty {
                        if let error = model.recoveryScanError {
                            Label("Не удалось проверить папку", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                            Text(model.folder.path).textSelection(.enabled)
                            Text(error).font(.callout).foregroundStyle(.secondary)
                            Button(model.scanningRecovery ? "Проверяем…" : "Проверить снова") { model.scanRecovery() }
                                .disabled(model.scanningRecovery)
                        } else if model.scanningRecovery {
                            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Проверяем папку…") }
                                .padding(.vertical, 28)
                        } else {
                            Label("Незавершённых записей в этой папке нет", systemImage: "checkmark.circle")
                                .padding(.vertical, 28)
                        }
                    }
                    ForEach(model.recoveries) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.manifest.created.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                                Text(AppModel.sizeString(item.bytes)).font(.caption).foregroundStyle(.secondary)
                                if model.recoveringID == item.id, let progress = model.audioProcessingProgress {
                                    Text("Обрабатываем звук… \(Int(progress * 100))%")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if model.recoveringID == item.id { ProgressView().controlSize(.small) }
                            Button("Восстановить") { model.recover(item) }.disabled(model.recoveringID != nil)
                        }.padding(14).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if let file = model.lastFile {
                        if let warning = model.savedAudioWarning {
                            Text("\(model.savedFileMessage). \(warning)").font(.callout)
                        }
                        Button("Показать последнее сохранённое видео", action: model.revealRecording).help(file.lastPathComponent)
                    }
                    if model.recoveryScanError == nil { Button("Открыть папку", action: model.revealFolder) }
                }.padding(.horizontal, 24).padding(.bottom, 24)
            }
        }.frame(width: 620, height: model.recoveryScanError == nil ? min(520, CGFloat(260 + model.recoveries.count * 86)) : 420)
            .tint(DeskStyle.accent).interactiveDismissDisabled(model.recoveringID != nil)
            .onExitCommand { if model.recoveringID == nil { model.sheet = nil } }
            .modifier(RecordingErrorAlert(model: model, isSheet: true))
    }
}
