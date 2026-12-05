import SwiftUI
import UIKit
import YiPaiCore

enum Screen {
    case record
    case settings
    case prompter
    case broll
    case processing(stage: String, progress: Float)
    case done(PipelineResult)
    case failed(message: String, input: URL)
}

/// 提词器
struct PrompterSettings: Codable {
    var script = ""
    /// 拍摄时在取景框上方滚动显示
    var show = true
    /// 按提词稿校对字幕
    var correctSubtitles = true
    /// 滚动速度：字/秒
    var speed = 4.0
    /// 字号（点）
    var fontSize = 26.0
}

@MainActor
final class AppModel: ObservableObject {
    @Published var screen: Screen = .record
    @Published var titleText: String { didSet { defaults.set(titleText, forKey: "title") } }
    @Published var subTitleText: String { didSet { defaults.set(subTitleText, forKey: "subTitle") } }
    @Published var llm: LlmConfig { didSet { saveLlm() } }
    @Published var prompter: PrompterSettings { didSet { savePrompter() } }
    @Published private(set) var useTitleImage: Bool
    /// 每次换图片 +1，让预览刷新
    @Published private(set) var titleImageVersion = 0
    @Published var settings: EditSettings { didSet { saveSettings() } }
    @Published var toast: String?
    /// 前置屏幕补光用暖光（约 4000K），否则用白光
    @Published var fillLightWarm: Bool { didSet { defaults.set(fillLightWarm, forKey: "fillLightWarm") } }
    @Published var fillLight: FillLight { didSet { defaults.set(fillLight.rawValue, forKey: "fillLight") } }

    /// 配图素材（按使用顺序）
    @Published var brollItems: [BrollItem] { didSet { saveBroll() } }
    /// 没按插图按钮时，让 AI 按配图说明自动决定插在哪
    @Published var autoBroll: Bool { didSet { defaults.set(autoBroll, forKey: "autoBroll") } }
    /// 本次录像里按住插图按钮记下的插图（原视频时间）；重试时继续用
    @Published private(set) var brollMarks: [BrollMark] = []
    /// 正在按住插图按钮：开始时间（秒）
    private var openMark: (item: UUID, start: Double)?

    private let defaults = UserDefaults.standard

    let titleImageURL = AppModel.titleImageFile
    private static let titleImageFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("title.png")
    let recordingURL = FileManager.default.temporaryDirectory.appendingPathComponent("yipai_recording.mov")

    init() {
        let defaults = UserDefaults.standard
        titleText = defaults.string(forKey: "title") ?? ""
        subTitleText = defaults.string(forKey: "subTitle") ?? ""
        fillLightWarm = defaults.object(forKey: "fillLightWarm") as? Bool ?? true
        fillLight = FillLight(rawValue: defaults.string(forKey: "fillLight") ?? "") ?? .auto
        if let data = defaults.data(forKey: "llm"), let c = try? JSONDecoder().decode(LlmConfig.self, from: data) {
            llm = c
        } else {
            llm = LlmConfig()
        }
        if let data = defaults.data(forKey: "prompter"),
           let p = try? JSONDecoder().decode(PrompterSettings.self, from: data) {
            prompter = p
        } else {
            prompter = PrompterSettings()
        }
        if let data = defaults.data(forKey: "broll"), let items = try? JSONDecoder().decode([BrollItem].self, from: data) {
            brollItems = items.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        } else {
            brollItems = []
        }
        autoBroll = defaults.object(forKey: "autoBroll") as? Bool ?? true
        if let data = defaults.data(forKey: "brollMarks"), let marks = try? JSONDecoder().decode([BrollMark].self, from: data) {
            brollMarks = marks
        }
        useTitleImage = defaults.bool(forKey: "useTitleImage") &&
            FileManager.default.fileExists(atPath: Self.titleImageFile.path)
        if let data = defaults.data(forKey: "settings"),
           let s = try? JSONDecoder().decode(EditSettings.self, from: data) {
            settings = s
        } else {
            settings = EditSettings()
        }
        restorePending()
    }

    private func saveBroll() {
        if let data = try? JSONEncoder().encode(brollItems) { defaults.set(data, forKey: "broll") }
    }

    private func saveMarks() {
        if let data = try? JSONEncoder().encode(brollMarks) { defaults.set(data, forKey: "brollMarks") }
    }

    // MARK: 拍摄时插图

    /// 下一个要插的素材（按顺序，每个用一次）
    var nextBrollIndex: Int { brollMarks.count }
    var nextBrollItem: BrollItem? { brollItems.indices.contains(nextBrollIndex) ? brollItems[nextBrollIndex] : nil }

    func recordingStarted() {
        brollMarks = []
        openMark = nil
        saveMarks()
    }

    /// 按下插图按钮；t 为录像时间（秒）
    func brollPressed(at t: Double) {
        guard let item = nextBrollItem, openMark == nil else { return }
        openMark = (item.id, t)
    }

    /// 松开插图按钮（或录制结束时还按着）
    func brollReleased(at t: Double) {
        guard let open = openMark else { return }
        openMark = nil
        // 太短的按一下也给足 1 秒，免得一闪而过
        brollMarks.append(BrollMark(itemID: open.item, start: open.start, end: max(t, open.start + 1)))
        saveMarks()
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: "settings") }
    }

    private func savePrompter() {
        if let data = try? JSONEncoder().encode(prompter) { defaults.set(data, forKey: "prompter") }
    }

    private func saveLlm() {
        if let data = try? JSONEncoder().encode(llm) { defaults.set(data, forKey: "llm") }
    }

    /// 发布时复制到剪贴板的全部文字：标题 + 概要 + 关键字（带 # 号）
    func publishText(_ result: PipelineResult) -> String {
        var lines: [String] = []
        let head = (TitleArt.lines(titleText) + TitleArt.lines(subTitleText)).joined(separator: " ")
        if !head.isEmpty { lines.append(head) }
        if !result.summary.isEmpty { lines.append(result.summary) }
        if !result.keywords.isEmpty { lines.append(result.keywords.map { "#" + $0 }.joined(separator: " ")) }
        return lines.joined(separator: "\n")
    }

    func setTitleImage(data: Data) {
        guard UIImage(data: data) != nil else {
            toast = "图片读取失败，请选择 PNG 图片"
            return
        }
        do {
            try data.write(to: titleImageURL, options: .atomic)
            useTitleImage = true
            defaults.set(true, forKey: "useTitleImage")
            titleImageVersion += 1
        } catch {
            toast = "图片保存失败"
        }
    }

    func clearTitleImage() {
        useTitleImage = false
        defaults.set(false, forKey: "useTitleImage")
    }

    var titleSpec: TitleSpec {
        TitleSpec(text: titleText, subText: subTitleText, imageURL: useTitleImage ? titleImageURL : nil)
    }

    /// 正在生成的录像路径；生成中 App 被系统关掉（内存不足、在后台太久）时，下次打开可以接着生成
    private static let pendingKey = "pendingInput"
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// 上次生成没完成就被关掉了：直接进入失败页，点「重试」接着生成
    private func restorePending() {
        // 只存文件名：App 的沙盒路径在升级后可能变化
        guard let name = defaults.string(forKey: Self.pendingKey) else { return }
        defaults.removeObject(forKey: Self.pendingKey)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        screen = .failed(
            message: "上次生成没完成，App 被系统关闭了（可能是切到了别的 App / 锁屏太久，或手机内存不足）。点「重试」重新生成。",
            input: url)
    }

    func process(_ input: URL) {
        let title = titleSpec
        let s = settings
        let llmConfig = llm
        let script = prompter.correctSubtitles ? prompter.script : ""
        screen = .processing(stage: "准备中", progress: 0)
        defaults.set(input.lastPathComponent, forKey: Self.pendingKey)
        UIApplication.shared.isIdleTimerDisabled = true
        // 切到后台时多争取一点时间；时间用完必须结束，否则系统会直接杀掉 App
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "yipai.process") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
        Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                endBackgroundTask()
            }
            do {
                let broll = Pipeline.BrollInput(items: brollItems, marks: brollMarks, auto: autoBroll)
                let result = try await Pipeline.run(input: input, title: title, settings: s, llm: llmConfig, script: script, broll: broll) { stage, p in
                    Task { @MainActor in
                        if case .processing = self.screen { self.screen = .processing(stage: stage, progress: p) }
                    }
                }
                defaults.removeObject(forKey: Self.pendingKey)
                screen = .done(result)
            } catch {
                defaults.removeObject(forKey: Self.pendingKey)
                screen = .failed(message: error.localizedDescription, input: input)
            }
        }
    }
}
