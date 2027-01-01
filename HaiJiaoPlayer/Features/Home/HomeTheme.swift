import SwiftUI

/// 首页 / 收藏 / 历史的青蓝绿配色（跟随系统深浅色；不改 Theme/Info.plist）。
enum HomePalette {

    /// 主强调色：青蓝绿
    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.24, green: 0.83, blue: 0.79)
            : Color(red: 0.05, green: 0.52, blue: 0.55)
    }

    /// 次级色：偏蓝的青
    static func accentDeep(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.17, green: 0.63, blue: 0.88)
            : Color(red: 0.07, green: 0.40, blue: 0.62)
    }

    /// 强调色的淡底（chip / 选中态）
    static func accentSoft(_ scheme: ColorScheme) -> Color {
        accent(scheme).opacity(scheme == .dark ? 0.24 : 0.13)
    }

    /// 页面底色
    static func screen(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.07)
            : Color(red: 0.945, green: 0.960, blue: 0.965)
    }

    /// 卡片底色
    static func card(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.13)
            : Color.white
    }

    /// 卡片描边
    static func stroke(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color.black.opacity(0.06)
    }

    /// 每日一篇的渐变底
    static func hero(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: [accent(scheme), accentDeep(scheme)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// 统一的卡片样式：内边距 + 圆角底 + 细描边
extension View {
    func homeCard(_ scheme: ColorScheme, radius: CGFloat = 16, selected: Bool = false) -> some View {
        self
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(selected ? HomePalette.accentSoft(scheme) : HomePalette.card(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(selected ? HomePalette.accent(scheme) : HomePalette.stroke(scheme),
                            lineWidth: selected ? 1.5 : 1)
            )
    }
}

/// 等宽网格列（iPhone 单列 / iPad 宽屏两列）
func homeGridColumns(_ count: Int) -> [GridItem] {
    let n = max(1, count)
    return Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: n)
}

/// 轻提示（底部小胶囊）
struct HomeToast: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color.black.opacity(0.78)))
            .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
    }
}

/// 空态卡片
struct HomeEmptyState: View {
    let icon: String
    let title: String
    let detail: String
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(HomePalette.accent(scheme))
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let label = actionLabel, let run = action {
                Button(action: run) {
                    Text(label)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .background(Capsule().fill(HomePalette.accent(scheme)))
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 22)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(HomePalette.card(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(HomePalette.stroke(scheme), lineWidth: 1)
        )
    }
}

/// 圆角小标签（视频 / 已读 / 作者数）
struct HomeBadge: View {
    let text: String
    let icon: String

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(text).font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(HomePalette.accent(scheme))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(HomePalette.accentSoft(scheme)))
    }
}

/// 圆角搜索框
struct HomeSearchField: View {
    let placeholder: String
    @Binding var text: String
    var onSubmit: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .font(.subheadline)
                .onSubmit { onSubmit?() }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(HomePalette.card(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(HomePalette.stroke(scheme), lineWidth: 1)
        )
    }
}
