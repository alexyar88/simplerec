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
                Text(model.hasScript ? "\(model.wordCount) слов · около \(model.scriptDuration)" : "Можно оставить пустым и записывать без суфлёра")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Открыть .txt…", action: model.importScript)
            }.padding(.horizontal, 24).padding(.top, 14)
            HStack {
                Text("Заметки в [скобках] будут приглушены.").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Text("⌘Z — отменить изменение").font(.caption).foregroundStyle(.tertiary)
            }.padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 24)
        }.frame(width: 650, height: 610).tint(.purple)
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
        }.padding(20).frame(width: 320).preferredColorScheme(.dark).tint(.purple)
    }
}

struct RecordingSettingsSheet: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Настройки записи", subtitle: "Камера, микрофон и место для готовых видео.") { model.sheet = nil }
            Form {
                Section("Камера и звук") {
                    HStack(alignment: .center, spacing: 20) {
                        CameraImage(model: model).frame(width: 174, height: 116)
                            .background(.black, in: RoundedRectangle(cornerRadius: 10))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .bottomTrailing) {
                                HStack(spacing: 6) {
                                    Button(action: model.mirrorCamera) {
                                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.white).frame(width: 30, height: 30)
                                            .background(model.settings.recording.mirrorOutput ? Color.purple : .black.opacity(0.7), in: Circle())
                                    }.buttonStyle(.plain)
                                        .help("Зеркальное отражение превью и записи")
                                        .accessibilityLabel("Отразить видео зеркально")
                                        .accessibilityValue(model.settings.recording.mirrorOutput ? "Включено" : "Выключено")
                                        .accessibilityAddTraits(model.settings.recording.mirrorOutput ? .isSelected : [])
                                    Button(action: model.rotateCamera) {
                                        Image(systemName: "rotate.right").font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.white).frame(width: 30, height: 30)
                                            .background(.black.opacity(0.7), in: Circle())
                                    }.buttonStyle(.plain)
                                        .help("Повернуть камеру на 90° по часовой стрелке. Сейчас: \(model.settings.recording.rotation.rawValue)°")
                                        .accessibilityLabel("Повернуть камеру на 90 градусов")
                                        .accessibilityValue("\(model.settings.recording.rotation.rawValue)°")
                                }.padding(7).disabled(model.phase.busy || model.settings.cameraID.isEmpty)
                            }
                        VStack(alignment: .leading, spacing: 12) {
                            Text(model.connected ? "Проверьте, как вы смотритесь в кадре" : "Включите камеру, чтобы проверить кадр")
                                .font(.callout).foregroundStyle(.secondary)
                            Button(model.connected ? "Выключить камеру" : "Включить камеру") {
                                model.connected ? model.disconnect() : model.connect()
                            }.disabled(model.connecting)
                            if model.connecting { ProgressView().controlSize(.small) }
                            else if model.connected { AudioMeter(level: model.audioLevel, enabled: model.settings.recording.includeAudio) }
                            Text("Видео сохраняется как в превью.")
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.vertical, 5)
                    Picker("Камера", selection: Binding(get: { model.settings.cameraID }, set: model.selectCamera)) {
                        if model.cameras.isEmpty { Text("Нет подключённой камеры").tag("") }
                        ForEach(model.cameras) { Text($0.name).tag($0.id) }
                    }.disabled(model.connecting)
                    Text("Поворот, отражение, формат и кадрирование запоминаются для каждой камеры.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Микрофон", selection: $model.settings.microphoneID) {
                        if model.microphones.isEmpty { Text("Микрофон не найден").tag("") }
                        ForEach(model.microphones) { Text($0.name).tag($0.id) }
                    }.disabled(!model.settings.recording.includeAudio || model.connecting)
                    Toggle("Записывать звук", isOn: $model.settings.recording.includeAudio).disabled(model.connecting)
                    if !model.settings.recording.includeAudio {
                        Label("Видео будет без звука", systemImage: "mic.slash").foregroundStyle(.orange).font(.callout)
                    }
                    Button("Обновить устройства", action: model.refreshDevices).font(.caption).disabled(model.connecting)
                }
                Section("Готовый файл") {
                    HStack {
                        Label(model.folder.lastPathComponent, systemImage: "folder")
                        Spacer()
                        Button("Изменить папку…", action: model.chooseFolder)
                    }
                    Text(model.settings.folderPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Picker("Размер файла", selection: $model.settings.recording.quality) {
                        ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
                    }
                    Text("Около \(model.estimatedSize) за 30 минут. Сохраняется автоматически в MP4.")
                        .font(.caption).foregroundStyle(.secondary)
                    if model.freeBytes > 0 {
                        Text("На диске свободно \(AppModel.sizeString(model.freeBytes))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("Отсчёт перед записью", selection: $model.settings.countdown) {
                        Text("Без отсчёта").tag(0); Text("3 секунды").tag(3)
                        Text("5 секунд").tag(5); Text("10 секунд").tag(10)
                    }
                    DisclosureGroup("Кадрирование") {
                        VStack(spacing: 16) {
                            ValueSlider(title: "Сдвиг влево / вправо", value: $model.settings.recording.cropX, range: 0...1, valueText: "")
                            ValueSlider(title: "Сдвиг вниз / вверх", value: $model.settings.recording.cropY, range: 0...1, valueText: "")
                            ValueSlider(title: "Приближение", value: $model.settings.recording.zoom, range: 1...2,
                                        valueText: String(format: "%.1f×", model.settings.recording.zoom))
                            HStack {
                                Button("Сбросить кадр") { model.settings.recording.cropX = 0.5; model.settings.recording.cropY = 0.5; model.settings.recording.zoom = 1 }
                                Spacer()
                                if model.outputSize.width > 0 {
                                    Text("\(Int(model.outputSize.width)) × \(Int(model.outputSize.height))").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.padding(.vertical, 10)
                    }
                }
            }.formStyle(.grouped)
        }.frame(width: 650, height: 640).tint(.purple)
            .onExitCommand { model.sheet = nil }
            .modifier(RecordingErrorAlert(model: model, isSheet: true))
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
        }.frame(width: 590).tint(.purple).onExitCommand { model.sheet = nil }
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
                        Label("Незавершённых записей в этой папке нет", systemImage: "checkmark.circle")
                            .padding(.vertical, 28)
                    }
                    ForEach(model.recoveries) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.manifest.created.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                                Text(AppModel.sizeString(item.bytes)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.recoveringID == item.id { ProgressView().controlSize(.small) }
                            Button("Восстановить") { model.recover(item) }.disabled(model.recoveringID != nil)
                        }.padding(14).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if let file = model.lastFile {
                        Button("Показать последнее сохранённое видео", action: model.revealRecording).help(file.lastPathComponent)
                    }
                    Button("Открыть папку", action: model.revealFolder)
                }.padding(.horizontal, 24).padding(.bottom, 24)
            }
        }.frame(width: 620, height: min(520, CGFloat(260 + model.recoveries.count * 86)))
            .tint(.purple).interactiveDismissDisabled(model.recoveringID != nil)
            .onExitCommand { if model.recoveringID == nil { model.sheet = nil } }
            .modifier(RecordingErrorAlert(model: model, isSheet: true))
    }
}
