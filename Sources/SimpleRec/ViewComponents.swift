import SwiftUI
import AppKit

struct CameraImage: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Group {
            if model.connected, let session = model.previewSession {
                NativeCameraPreview(session: session, sourceSize: model.sourceSize,
                                    options: model.settings.recording)
                    .aspectRatio(model.settings.recording.aspect.ratio, contentMode: .fit)
            } else {
                Image(systemName: model.connecting ? "video" : "video.slash")
                    .font(.system(size: 18, weight: .light)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.accessibilityLabel(model.connected ? "Превью камеры" : "Камера выключена")
    }
}

struct AudioMeter: View {
    let level: Float
    let enabled: Bool
    var compact = false
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: enabled ? "mic" : "mic.slash")
                .foregroundStyle(enabled ? Color.secondary : .orange)
            if enabled {
                GeometryReader { geometry in
                    Capsule().fill(.quaternary)
                    Capsule().fill(level > 0.9 ? Color.orange : Color.green)
                        .frame(width: max(2, geometry.size.width * CGFloat(level)))
                }.frame(height: 4)
            }
            if !compact || !enabled {
                Text(enabled ? (level > 0.9 ? "Слишком громко" : "Микрофон") : "Без звука")
                    .font(.caption).foregroundStyle(enabled ? Color.secondary : .orange)
            }
        }.help(enabled ? "Уровень микрофона" : "Видео записывается без звука. Включить микрофон можно в настройках.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(enabled ? "Уровень микрофона \(Int(level * 100)) процентов" : "Запись без звука")
    }
}

struct ValueSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let valueText: String
    var body: some View {
        VStack(spacing: 5) {
            HStack { Text(title); Spacer(); Text(valueText).monospacedDigit().foregroundStyle(.secondary) }.font(.callout)
            Slider(value: $value, in: range).accessibilityLabel(title)
        }
    }
}

struct SheetHeader: View {
    let title: String
    let subtitle: String
    var canClose = true
    let done: () -> Void
    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Готово", action: done).keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(!canClose)
        }.padding(24)
    }
}

struct RecordingErrorAlert: ViewModifier {
    @ObservedObject var model: AppModel
    var isSheet = false
    func body(content: Content) -> some View {
        content.alert("Не удалось выполнить действие", isPresented: Binding(
            get: { model.errorMessage != nil && (isSheet == (model.sheet != nil)) }, set: { if !$0 { model.errorMessage = nil } }
        )) {
            if model.permissionHelp {
                Button("Системные настройки…") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
                    model.permissionHelp = false
                }
            }
            Button("Понятно", role: .cancel) { model.errorMessage = nil; model.permissionHelp = false }
        } message: { Text(model.errorMessage ?? "") }
    }
}
