import SwiftUI

/// 图片查看器：双指缩放 / 单指拖动 / 双击 1x↔2.5x / 左右箭头切图 / 关闭。
///
/// 对应安卓版 `ui/post/ImageViewer.kt` + `ImageZoomMath.kt` + `ImagePagerMath.kt`。
///
/// SwiftUI 关键点：
///  - `MagnificationGesture` 做捏合缩放（iOS 17+ 改名 `MagnifyGesture`，
///    这里用 `.simultaneously` 兼容单指拖动）
///  - `DragGesture` 做平移（**必须用累计位移 translation**，不是每帧增量，
///    和安卓版踩过的坑一样）
///  - 双击用 `onTapGesture(count: 2)`，但会和 `onTapGesture(count: 1)` 抢 ——
//!    所以**只挂一个** tap 手势（`count: 2` 的优先级高于 `count: 1`），
///    单击用 `.onTapGesture(count: 2)` 的 fallback 处理。
@MainActor
public struct ImageViewerView: View {

    let images: [String]
    @State private var index: Int
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var committedScale: CGFloat = 1
    @State private var committedOffset: CGSize = .zero
    @State private var showChrome = true

    @Environment(\.dismiss) private var dismiss

    public init(images: [String], startIndex: Int = 0) {
        self.images = images
        _index = State(initialValue: startIndex)
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if images.indices.contains(index) {
                AsyncImage(url: URL(string: images[index])) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .scaleEffect(scale)
                            .offset(offset)
                            .gesture(gesture)
                    case .failure:
                        Text("图片加载失败").foregroundStyle(.white)
                    case .empty:
                        ProgressView()
                    @unknown default:
                        EmptyView()
                    }
                }
                .clipped()
            }

            // 顶部：关闭 + 计数
            if showChrome {
                VStack {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                        Spacer()
                        Text("\(index + 1) / \(images.count)")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Spacer()
                        Text("\(Int(scale * 100))%")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                    }
                    .padding()
                    .background(Color.black.opacity(0.4))
                    Spacer()
                }
            }

            // 左右箭头切图
            if images.count > 1 {
                HStack {
                    arrowButton(systemName: "chevron.left") { step(-1) }
                    Spacer()
                    arrowButton(systemName: "chevron.right") { step(1) }
                }
                .padding(.horizontal, 12)
            }
        }
        .statusBarHidden(true)
        .onTapGesture(count: 2) {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                if scale > 1.2 {
                    scale = 1; committedScale = 1
                    offset = .zero; committedOffset = .zero
                } else {
                    scale = 2.5; committedScale = 2.5
                }
            }
        }
    }

    // MARK: - 手势

    private var gesture: some Gesture {
        let magnify = MagnificationGesture()
            .onChanged { value in
                scale = min(max(committedScale * value, 0.5), 6)
            }
            .onEnded { _ in
                committedScale = scale
                if scale <= 1 {
                    scale = 1; committedScale = 1
                    withAnimation(.spring) { offset = .zero; committedOffset = .zero }
                }
            }

        let drag = DragGesture(minimumDistance: 8)
            .onChanged { value in
                // 累计位移：committedOffset + translation
                offset = CGSize(width: committedOffset.width + value.translation.width,
                               height: committedOffset.height + value.translation.height)
            }
            .onEnded { _ in
                committedOffset = offset
            }

        return magnify.simultaneously(with: drag)
    }

    private func arrowButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.title)
                .foregroundStyle(.white)
                .padding(10)
                .background(Circle().fill(Color.black.opacity(0.35)))
        }
        .buttonStyle(.plain)
    }

    private func step(_ delta: Int) {
        let next = index + delta
        guard images.indices.contains(next) else { return }
        index = next
        scale = 1; committedScale = 1
        offset = .zero; committedOffset = .zero
    }
}
