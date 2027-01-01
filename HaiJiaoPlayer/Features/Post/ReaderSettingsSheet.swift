import SwiftUI
import UIKit

/// 阅读纸张模式（`AppSettings.readerPaper`：0 跟随系统 / 1 暖纸 / 2 夜间）。
///
/// 纸张颜色集中定义在这里，帖子详情页、图片查看器（只用于浅色提示）、设置页共用同一套，
/// 保证"页面背景和文字统一"。
public enum ReaderPaperMode: Int, CaseIterable, Identifiable {

    case system = 0
    case warm = 1
    case night = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .warm: return "暖纸"
        case .night: return "夜间"
        }
    }

    public var detail: String {
        switch self {
        case .system: return "跟随系统深浅色"
        case .warm: return "米黄纸面 + 深色文字"
        case .night: return "深夜黑底 + 浅色文字"
        }
    }

    public var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .warm: return "book"
        case .night: return "moon.stars"
        }
    }

    /// 把持久化的整数（可能越界）解析成模式
    public static func resolve(_ raw: Int) -> ReaderPaperMode {
        ReaderPaperMode(rawValue: ReaderMath.clampPaper(raw)) ?? .system
    }

    /// 夜间必须用浅色文字；暖纸固定深色文字；跟随系统按系统深浅色
    public func isDark(for scheme: ColorScheme) -> Bool {
        switch self {
        case .system: return scheme == .dark
        case .warm: return false
        case .night: return true
        }
    }

    /// 让状态栏 / 导航栏也跟着纸张走：夜间用深色外观、暖纸用浅色外观
    public func preferredColorScheme() -> ColorScheme? {
        switch self {
        case .system: return nil
        case .warm: return .light
        case .night: return .dark
        }
    }

    public func background(for scheme: ColorScheme) -> Color {
        switch self {
        case .system:
            return Color(uiColor: .systemBackground)
        case .warm:
            return Color(red: 0.961, green: 0.925, blue: 0.843)   // #F5ECD7
        case .night:
            return Color(red: 0.067, green: 0.075, blue: 0.086)   // #111316
        }
    }

    public func primaryText(for scheme: ColorScheme) -> Color {
        switch self {
        case .system:
            return Color(uiColor: .label)
        case .warm:
            return Color(red: 0.200, green: 0.161, blue: 0.110)   // 深棕
        case .night:
            return Color(red: 0.894, green: 0.906, blue: 0.922)   // 浅灰白
        }
    }

    public func secondaryText(for scheme: ColorScheme) -> Color {
        switch self {
        case .system:
            return Color(uiColor: .secondaryLabel)
        case .warm:
            return Color(red: 0.478, green: 0.416, blue: 0.322)
        case .night:
            return Color(red: 0.596, green: 0.635, blue: 0.678)
        }
    }

    /// 卡片 / 按钮底色
    public func cardBackground(for scheme: ColorScheme) -> Color {
        switch self {
        case .system:
            return Color(uiColor: .secondarySystemBackground)
        case .warm:
            return Color(red: 0.922, green: 0.878, blue: 0.784)
        case .night:
            return Color(red: 0.106, green: 0.118, blue: 0.133)
        }
    }

    /// 分割线
    public func separator(for scheme: ColorScheme) -> Color {
        switch self {
        case .system:
            return Color(uiColor: .separator)
        case .warm:
            return Color(red: 0.784, green: 0.729, blue: 0.608)
        case .night:
            return Color(red: 0.180, green: 0.200, blue: 0.224)
        }
    }
}

/// 阅读设置弹窗：字号 / 行距 / 纸张背景，**直接绑定 `AppSettings`，改完立刻生效**。
///
/// 从帖子详情页工具栏的 `textformat.size` 按钮弹出，也可以从设置页的"阅读"分区改，
/// 两处共用同一组 `@Published` 持久化字段，不需要"保存"按钮。
@MainActor
public struct ReaderSettingsSheet: View {

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    private var paper: ReaderPaperMode {
        ReaderPaperMode.resolve(settings.readerPaper)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    sizeRow
                    spacingRow
                    paperRow
                } header: {
                    Text("排版")
                } footer: {
                    Text("修改立即生效，并会记在本机；正文、标题、行距和纸张同时跟随。")
                }

                Section("效果预览") {
                    previewCard
                }

                Section {
                    Button {
                        resetDefaults()
                    } label: {
                        Label("恢复默认（17 pt · 1.6 · 跟随系统）", systemImage: "arrow.counterclockwise")
                    }
                } footer: {
                    Text("默认字号 17 pt 与系统正文一致。")
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 行

    private var sizeRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("字号").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(Int(settings.readerSize.rounded())) pt")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Text("A").font(.system(size: 13))
                Slider(value: $settings.readerSize, in: 13...26, step: 0.5)
                    .accessibilityLabel("正文字号")
                    .accessibilityValue("\(Int(settings.readerSize.rounded())) pt")
                Text("A").font(.system(size: 24))
            }
        }
    }

    private var spacingRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("行距").font(.subheadline.weight(.semibold))
                Spacer()
                Text(String(format: "%.2f 倍", settings.readerSpacing))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $settings.readerSpacing, in: 1.2...2.2, step: 0.05)
                .accessibilityLabel("行距")
                .accessibilityValue(String(format: "%.2f 倍", settings.readerSpacing))
        }
    }

    private var paperRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("纸张背景").font(.subheadline.weight(.semibold))
            Picker("纸张背景", selection: Binding(
                get: { ReaderPaperMode.resolve(settings.readerPaper) },
                set: { settings.readerPaper = $0.rawValue }
            )) {
                ForEach(ReaderPaperMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 10) {
                ForEach(ReaderPaperMode.allCases) { mode in
                    paperSwatch(mode)
                }
            }
        }
    }

    private func paperSwatch(_ mode: ReaderPaperMode) -> some View {
        let selected = mode == paper
        return VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 8)
                .fill(mode.background(for: colorScheme))
                .frame(height: 34)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.35),
                                      lineWidth: selected ? 2 : 1)
                )
                .overlay(
                    VStack(alignment: .leading, spacing: 3) {
                        Text("正文").font(.system(size: 9)).foregroundStyle(mode.primaryText(for: colorScheme))
                        Text("12-31").font(.system(size: 7)).foregroundStyle(mode.secondaryText(for: colorScheme))
                    }
                )
            Text(mode.title)
                .font(.caption2)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { settings.readerPaper = mode.rawValue }
        .accessibilityAddTraits(selected ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }

    // MARK: - 预览

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("示例标题 · 排版预览")
                .font(.system(size: CGFloat(ReaderMath.titleFontSize(base: settings.readerSize)), weight: .bold))
                .foregroundStyle(paper.primaryText(for: colorScheme))
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("2026-12-31 · 示例作者")
                .font(.caption)
                .foregroundStyle(paper.secondaryText(for: colorScheme))

            Text("这是正文预览：字号、行距和纸张背景会立刻应用到帖子详情页的正文、小标题和图片说明上。滚动阅读时，离开页面会记住读到哪一块。")
                .font(.system(size: CGFloat(ReaderMath.clampFontSize(settings.readerSize))))
                .lineSpacing(CGFloat(ReaderMath.readerLineSpacing(multiplier: settings.readerSpacing,
                                                                   fontSize: settings.readerSize)))
                .foregroundStyle(paper.primaryText(for: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(paper.background(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(paper.separator(for: colorScheme), lineWidth: 1)
        )
    }

    // MARK: - 恢复默认

    private func resetDefaults() {
        settings.readerSize = ReaderMath.defaultFontSize
        settings.readerSpacing = ReaderMath.defaultLineSpacing
        settings.readerPaper = ReaderMath.defaultPaper
    }
}
