import XCTest
// SwiftPM 下模块叫 HaiJiaoCore；Xcode 工程里的测试 target 只能看到 App 模块 HaiJiaoPlayer
#if canImport(HaiJiaoCore)
@testable import HaiJiaoCore
#else
@testable import HaiJiaoPlayer
#endif

/// 1.3.0 图片纯逻辑单测：宽高比 / 占位高度 / 降采样目标 / 解码字节成本 / LRU 宽高比缓存。
///
/// 依赖 `Package.swift` 的 HaiJiaoCore sources 已包含 `Core/ImageAspectRules.swift`
/// （1.3.0 新增，契约要求加入）。
///
/// 全部用虚构数据（`example.invalid`）与临时 `UserDefaults` suite，不触碰真实用户数据。
final class ImageAspect130Tests: XCTestCase {

    private var suiteName: String = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "image-aspect-130-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        ImageAspectStore.incognitoResolver = nil
    }

    override func tearDown() {
        ImageAspectStore.incognitoResolver = nil
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func makeStore(limit: Int = ImageAspectStore.limit) -> ImageAspectStore {
        ImageAspectStore(defaults: defaults, limit: limit)
    }

    // MARK: - 宽高比

    func testAspectRatioRejectsInvalidSizes() {
        XCTAssertEqual(ImageAspectRules.aspectRatio(pixelWidth: 1600, pixelHeight: 1200) ?? 0, 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(ImageAspectRules.aspectRatio(pixelWidth: 1080, pixelHeight: 1920) ?? 0, 0.5625, accuracy: 0.0001)
        XCTAssertNil(ImageAspectRules.aspectRatio(pixelWidth: 0, pixelHeight: 100))
        XCTAssertNil(ImageAspectRules.aspectRatio(pixelWidth: 100, pixelHeight: 0))
        XCTAssertNil(ImageAspectRules.aspectRatio(pixelWidth: -10, pixelHeight: 10))
        XCTAssertNil(ImageAspectRules.aspectRatio(width: .nan, height: 10))
        // 极端比例当脏数据丢掉（长宽比 > 5）
        XCTAssertNil(ImageAspectRules.aspectRatio(pixelWidth: 10000, pixelHeight: 10))
    }

    func testPlaceholderRatioFallsBackToFourThree() {
        XCTAssertEqual(ImageAspectRules.placeholderRatio(nil), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(ImageAspectRules.placeholderRatio(.nan), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(ImageAspectRules.placeholderRatio(0), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(ImageAspectRules.placeholderRatio(2.0), 2.0, accuracy: 0.0001)
        XCTAssertEqual(ImageAspectRules.placeholderRatio(999), 5.0, accuracy: 0.0001)
    }

    func testPlaceholderHeight() {
        // 宽度 300，比例 4:3 → 高 225
        XCTAssertEqual(ImageAspectRules.placeholderHeight(forWidth: 300, ratio: 4.0 / 3.0), 225, accuracy: 0.0001)
        // 宽度 300，比例 0.5（竖长图）→ 高 600
        XCTAssertEqual(ImageAspectRules.placeholderHeight(forWidth: 300, ratio: 0.5), 600, accuracy: 0.0001)
        // 非法宽度 → 0
        XCTAssertEqual(ImageAspectRules.placeholderHeight(forWidth: 0, ratio: 1.5), 0, accuracy: 0.0001)
        XCTAssertEqual(ImageAspectRules.placeholderHeight(forWidth: .nan, ratio: 1.5), 0, accuracy: 0.0001)
    }

    // MARK: - 降采样

    func testDownsampleTargetKeepsAspectAndDoesNotUpscale() {
        // 4000×3000 → 长边 1600 → 1600×1200
        let big = ImageAspectRules.downsampleTarget(sourceWidth: 4000, sourceHeight: 3000, maxPixel: 1600)
        XCTAssertEqual(big.width, 1600)
        XCTAssertEqual(big.height, 1200)
        // 小图不放大
        let small = ImageAspectRules.downsampleTarget(sourceWidth: 800, sourceHeight: 600, maxPixel: 1600)
        XCTAssertEqual(small.width, 800)
        XCTAssertEqual(small.height, 600)
        // 竖图：长边是高度
        let tall = ImageAspectRules.downsampleTarget(sourceWidth: 1000, sourceHeight: 4000, maxPixel: 1600)
        XCTAssertEqual(tall.width, 400)
        XCTAssertEqual(tall.height, 1600)
        // 非法尺寸
        let bad = ImageAspectRules.downsampleTarget(sourceWidth: 0, sourceHeight: 100, maxPixel: 1600)
        XCTAssertEqual(bad.width, 0)
        XCTAssertEqual(bad.height, 0)
    }

    func testDownsampleTargetNeverExceedsCap() {
        let target = ImageAspectRules.downsampleTarget(sourceWidth: 12000, sourceHeight: 9000, maxPixel: 1600)
        XCTAssertEqual(max(target.width, target.height), 1600)
        // 极端长图至少保留 1 像素，不会变成 0
        let extreme = ImageAspectRules.downsampleTarget(sourceWidth: 10000, sourceHeight: 1, maxPixel: 1600)
        XCTAssertEqual(extreme.width, 1600)
        XCTAssertEqual(extreme.height, 1)
    }

    func testMaxPixelTargetUsesDisplayPixels() {
        // 393pt @3x = 1179px，低于 1600 上限 → 用 1179
        XCTAssertEqual(ImageAspectRules.maxPixelTarget(displayWidth: 393, scale: 3), 1179)
        // 大屏 iPad 12.9" @2x = 2732px → 封顶 1600
        XCTAssertEqual(ImageAspectRules.maxPixelTarget(displayWidth: 1366, scale: 2), 1600)
        // 非法输入 → 用上限
        XCTAssertEqual(ImageAspectRules.maxPixelTarget(displayWidth: 0, scale: 3), 1600)
        XCTAssertEqual(ImageAspectRules.maxPixelTarget(displayWidth: .nan, scale: 3), 1600)
        // 查看器上限 2048 也要被硬上限 3072 压住
        XCTAssertEqual(ImageAspectRules.maxPixelTarget(displayWidth: 5000, scale: 3, cap: 99999),
                       ImageAspectRules.maxPixelCap)
    }

    // MARK: - 解码字节成本

    func testDecodedCostIsFourBytesPerPixel() {
        XCTAssertEqual(ImageAspectRules.decodedCost(width: 1600, height: 1200), 1600 * 1200 * 4)
        XCTAssertEqual(ImageAspectRules.decodedCost(width: 0, height: 100), 0)
        XCTAssertEqual(ImageAspectRules.decodedCost(width: -1, height: 100), 0)
        XCTAssertEqual(ImageAspectRules.decodedCost(pointWidth: 393, pointHeight: 300, scale: 3),
                       1179 * 900 * 4)
        XCTAssertEqual(ImageAspectRules.decodedCost(pointWidth: .nan, pointHeight: 300, scale: 3), 0)
    }

    // MARK: - LRU

    func testLruOrderMovesKeyToTailAndEvictsOldest() {
        var order: [String] = []
        for k in ["a", "b", "c"] { order = ImageAspectRules.lruOrder(order, inserting: k, limit: 3) }
        XCTAssertEqual(order, ["a", "b", "c"])
        // 再插入 d → 淘汰最旧的 a
        order = ImageAspectRules.lruOrder(order, inserting: "d", limit: 3)
        XCTAssertEqual(order, ["b", "c", "d"])
        // 命中已存在的 b → 移到队尾，不淘汰
        order = ImageAspectRules.lruOrder(order, inserting: "b", limit: 3)
        XCTAssertEqual(order, ["c", "d", "b"])
        // limit 1 时永远只留最近一个
        XCTAssertEqual(ImageAspectRules.lruOrder(["x"], inserting: "y", limit: 1), ["y"])
    }

    func testKeptKeys() {
        XCTAssertEqual(ImageAspectRules.keptKeys(["a", "b", "c", "d"], limit: 2), ["c", "d"])
        XCTAssertEqual(ImageAspectRules.keptKeys([], limit: 300), [])
    }

    func testKeyNormalization() {
        XCTAssertEqual(ImageAspectRules.key(for: "  https://cdn.example.invalid/a.jpg#frag "),
                       "https://cdn.example.invalid/a.jpg")
        XCTAssertEqual(ImageAspectRules.key(for: "https://cdn.example.invalid/a.jpg?v=2"),
                       "https://cdn.example.invalid/a.jpg?v=2")
        XCTAssertEqual(ImageAspectRules.key(for: ""), "")
    }

    // MARK: - ImageAspectStore

    func testStoreRecordsAndReadsAspectRatio() {
        let store = makeStore()
        XCTAssertNil(store.aspectRatio(for: "https://cdn.example.invalid/a.jpg"))
        store.record(url: "https://cdn.example.invalid/a.jpg", pixelWidth: 1600, pixelHeight: 1200)
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/a.jpg") ?? 0, 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(store.count, 1)
        // 同一张图带不同 fragment 视为同一张
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/a.jpg#top") ?? 0,
                       4.0 / 3.0, accuracy: 0.0001)
        // 空 URL / 非法尺寸不写
        store.record(url: "", pixelWidth: 100, pixelHeight: 100)
        store.record(url: "https://cdn.example.invalid/b.jpg", pixelWidth: 0, pixelHeight: 100)
        XCTAssertEqual(store.count, 1)
    }

    func testStoreEvictsByLRUWhenOverLimit() {
        let store = makeStore(limit: 3)
        for i in 1...5 {
            store.record(url: "https://cdn.example.invalid/\(i).jpg", ratio: Double(i))
        }
        XCTAssertEqual(store.count, 3)
        XCTAssertNil(store.aspectRatio(for: "https://cdn.example.invalid/1.jpg"))
        XCTAssertNil(store.aspectRatio(for: "https://cdn.example.invalid/2.jpg"))
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/3.jpg") ?? 0, 3, accuracy: 0.0001)
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/5.jpg") ?? 0, 5, accuracy: 0.0001)
        XCTAssertEqual(store.lruKeys, ["https://cdn.example.invalid/3.jpg",
                                       "https://cdn.example.invalid/4.jpg",
                                       "https://cdn.example.invalid/5.jpg"])
        // 再记一次 3 → 变成最近使用，4 变成最旧
        store.record(url: "https://cdn.example.invalid/3.jpg", ratio: 3)
        XCTAssertEqual(store.lruKeys.last, "https://cdn.example.invalid/3.jpg")
        store.record(url: "https://cdn.example.invalid/6.jpg", ratio: 6)
        XCTAssertNil(store.aspectRatio(for: "https://cdn.example.invalid/4.jpg"))
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/3.jpg") ?? 0, 3, accuracy: 0.0001)
    }

    func testStoreDefaultLimitIs300() {
        XCTAssertEqual(ImageAspectStore.limit, 300)
        XCTAssertEqual(ImageAspectRules.maxStoredAspects, 300)
        XCTAssertEqual(ImageAspectStore.defaultsKey, "image_aspects")
    }

    func testStoreDoesNotWriteInIncognito() {
        let store = makeStore()
        store.record(url: "https://cdn.example.invalid/a.jpg", ratio: 1.5, incognito: true)
        XCTAssertEqual(store.count, 0)
        XCTAssertNil(store.aspectRatio(for: "https://cdn.example.invalid/a.jpg"))

        // 无痕 resolver 生效时同样不写、不读
        store.record(url: "https://cdn.example.invalid/b.jpg", ratio: 1.5)
        XCTAssertEqual(store.count, 1)
        ImageAspectStore.incognitoResolver = { true }
        store.record(url: "https://cdn.example.invalid/c.jpg", ratio: 1.5)
        XCTAssertEqual(store.count, 1)
        XCTAssertNil(store.aspectRatio(for: "https://cdn.example.invalid/b.jpg"))
    }

    func testStorePersistsAndClearRemovesEverything() {
        let first = makeStore()
        first.record(url: "https://cdn.example.invalid/a.jpg", ratio: 0.75)
        // 新实例从同一个 UserDefaults 读回
        let second = makeStore()
        XCTAssertEqual(second.aspectRatio(for: "https://cdn.example.invalid/a.jpg") ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertEqual(second.lruKeys, ["https://cdn.example.invalid/a.jpg"])

        second.clear()
        XCTAssertEqual(second.count, 0)
        XCTAssertNil(second.aspectRatio(for: "https://cdn.example.invalid/a.jpg"))
        XCTAssertNil(defaults.data(forKey: ImageAspectStore.defaultsKey))
        // 清空后新实例也是空的
        XCTAssertEqual(makeStore().count, 0)
    }

    func testStoreSanitizesStoredRatios() {
        let store = makeStore()
        // 极端值被夹到 0.2...5
        store.record(url: "https://cdn.example.invalid/huge.jpg", ratio: 100)
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/huge.jpg") ?? 0, 5.0, accuracy: 0.0001)
        store.record(url: "https://cdn.example.invalid/tiny.jpg", ratio: 0.001)
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/tiny.jpg") ?? 0, 0.2, accuracy: 0.0001)
        // NaN / 负数不写
        store.record(url: "https://cdn.example.invalid/nan.jpg", ratio: .nan)
        store.record(url: "https://cdn.example.invalid/neg.jpg", ratio: -2)
        XCTAssertEqual(store.count, 2)
    }

    func testStoreSurvivesCorruptPayload() {
        defaults.set(Data("not json".utf8), forKey: ImageAspectStore.defaultsKey)
        let store = makeStore()
        XCTAssertEqual(store.count, 0)
        store.record(url: "https://cdn.example.invalid/a.jpg", ratio: 1.25)
        XCTAssertEqual(store.aspectRatio(for: "https://cdn.example.invalid/a.jpg") ?? 0, 1.25, accuracy: 0.0001)
    }
}
