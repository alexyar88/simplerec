import SwiftUI
import AppKit

struct CameraImage: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Group {
            if model.connected, let session = model.previewSession {
                NativeCameraPreview(session: session, sourceSize: model.sourceSize,
                                    options: model.settings.recording)
                    .overlay {
                        if model.workspace.showPreviewGrid {
                            RuleOfThirdsGrid()
                                .stroke(.white.opacity(0.4), lineWidth: 1)
                                .background { RuleOfThirdsGrid().stroke(.black.opacity(0.22), lineWidth: 2) }
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .aspectRatio(model.settings.recording.aspect.ratio, contentMode: .fit)
            } else {
                Image(systemName: model.connecting ? "video" : "video.slash")
                    .font(.system(size: 18, weight: .light)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.accessibilityLabel(model.connected ? "Превью камеры" : "Камера выключена")
    }
}

struct RuleOfThirdsGrid: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            for index in 1...2 {
                let x = rect.minX + rect.width * CGFloat(index) / 3
                let y = rect.minY + rect.height * CGFloat(index) / 3
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        }
    }
}

struct AudioMeterReading: Equatable {
    static let segmentCount = 16
    let segments: Int
    let caption: String

    init(level: Float) {
        let signal = level.isFinite ? min(1, max(0, level)) : 0
        let fraction = (20 * log10(Double(max(signal, 0.001))) + 60) / 60
        segments = signal <= 0.001 ? 0 : Int(ceil(min(1, fraction) * Double(Self.segmentCount)))
        caption = signal > 0.9 ? "Слишком громко" : (signal < 0.005 ? "Проверьте звук" : "Звук есть")
    }
}

final class AudioMeterState: ObservableObject {
    @Published private(set) var reading = AudioMeterReading(level: 0)

    func update(level: Float) {
        let next = AudioMeterReading(level: level)
        if next != reading { reading = next }
    }
}

struct AudioMeter: View {
    @ObservedObject var meter: AudioMeterState
    let enabled: Bool
    var compact = false
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: enabled ? "mic" : "mic.slash")
                .foregroundStyle(enabled ? Color.secondary : .orange)
            if enabled {
                GeometryReader { geometry in
                    HStack(spacing: 2) {
                        ForEach(0..<AudioMeterReading.segmentCount, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(index < meter.reading.segments ? (index > 13 ? Color.orange : DeskStyle.success) : Color.white.opacity(0.10))
                                .frame(width: max(1, (geometry.size.width - 30) / 16))
                        }
                    }
                }.frame(minWidth: 45, maxWidth: 120).frame(height: 7)
            }
            if !compact || !enabled {
                Text(enabled ? meter.reading.caption : "Без звука")
                    .font(.caption).foregroundStyle(enabled ? Color.secondary : .orange)
                    .fixedSize()
            }
        }.help(enabled ? "Скажите несколько слов: индикатор должен двигаться. Оранжевый — слишком громко." : "Видео записывается без звука. Включить микрофон можно в настройках.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(enabled ? "Микрофон: \(meter.reading.caption)" : "Запись без звука")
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

/// Shared palette keeps controls legible even when the main window is inactive.
enum DeskStyle {
    static let background = Color(red: 0.075, green: 0.082, blue: 0.10)
    static let accent = Color(red: 0.65, green: 0.60, blue: 1)
    static let action = Color(red: 0.39, green: 0.32, blue: 0.76)
    static let record = Color(red: 0.86, green: 0.22, blue: 0.28)
    static let success = Color(red: 0.35, green: 0.83, blue: 0.64)
}

extension View {
    func deskCard() -> some View {
        padding(14)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.065)))
    }
}

struct RecordActionStyle: ButtonStyle {
    let color: Color
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(LinearGradient(colors: [enabled ? color : Color(white: 0.25), enabled ? color.opacity(0.85) : Color(white: 0.22)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(configuration.isPressed ? 0.06 : 0.16)))
            .brightness(configuration.isPressed ? -0.08 : 0)
            .opacity(enabled ? 1 : 0.7)
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct WindowToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label
                .foregroundStyle(configuration.isOn ? DeskStyle.accent : Color.secondary)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(configuration.isOn ? DeskStyle.accent.opacity(0.12) : Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(configuration.isOn ? DeskStyle.accent.opacity(0.23) : Color.white.opacity(0.08)))
        }.buttonStyle(.plain).accessibilityValue(configuration.isOn ? "Показано" : "Скрыто")
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}
