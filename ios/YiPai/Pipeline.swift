import AVFoundation
import Photos
import YiPaiCore

struct PipelineError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct PipelineResult {
    /// 成品文件（保留到下一次生成，供发布使用）
    let fileURL: URL
    let inputDuration: Double
    let plan: EditPlan
    /// 大模型给出的内容概要和关键字（没配置或失败时为空）
    var summary = ""
    var keywords: [String] = []
    var llmNote = ""
}

/// 一键成片：提取声音 → 识别 → 精剪决策 → 导出 → 存相册
enum Pipeline {
    static func run(
        input: URL,
        title: TitleSpec,
        settings: EditSettings,
        llm: LlmConfig,
        script: String,
        broll: BrollInput,
        progress: @escaping (String, Float) -> Void
    ) async throws -> PipelineResult {
        let asset = AVURLAsset(url: input)
        let duration = try await asset.load(.duration).seconds

        // 按过插图按钮就按按钮来；否则（开了 AI 配图、有写说明的素材、配了大模型）让 AI 决定
        let useAI = broll.marks.isEmpty && broll.auto && llm.enabled && broll.items.contains { !$0.caption.isBlank }
        let brollKey = useAI ? broll.items.map { "\($0.id)=\($0.caption)" }.joined(separator: ",") : ""
        let key = cacheKey(input: input, settings: settings, llm: llm, script: script + "\u{2}" + brollKey)
        let edit: EditCache
        if let key, let cached = loadCache(), cached.key == key {
            // 上次已经识别、纠错完，只是生成视频时被打断：直接重新生成
            edit = cached
        } else {
            var fresh = try await analyze(input: input, duration: duration, settings: settings, llm: llm, script: script,
                                          brollItems: useAI ? broll.items : [], progress: progress)
            if let key {
                fresh.key = key
                saveCache(fresh)
            }
            edit = fresh
        }
        try Task.checkCancellation()
        let plan = edit.plan
        let marks = useAI ? edit.aiMarks : broll.marks
        let inserts = renderInserts(marks, items: broll.items, plan: plan)
        var note = edit.note
        if !broll.marks.isEmpty {
            note += (note.isEmpty ? "" : "\n") + "配图：按插图按钮插入 \(inserts.count) 处"
        } else if useAI {
            note += (note.isEmpty ? "" : "\n") + "配图：AI 插入 \(inserts.count) 处"
        }

        progress("生成视频", 0.5)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("yipai_output.mp4")
        try? FileManager.default.removeItem(at: output)
        try await VideoRenderer.render(input: asset, output: output, plan: plan, title: title, inserts: inserts) { p in
            progress("生成视频", 0.5 + p * 0.45)
        }

        progress("保存到相册", 0.97)
        try await saveToPhotos(output)
        clearCache()
        return PipelineResult(fileURL: output, inputDuration: duration, plan: plan,
                              summary: edit.summary, keywords: edit.keywords, llmNote: note)
    }

    /// 识别 → 按提词稿校对 → 大模型纠错 → 精剪决策
    private static func analyze(
        input: URL,
        duration: Double,
        settings: EditSettings,
        llm: LlmConfig,
        script: String,
        brollItems: [BrollItem],
        progress: @escaping (String, Float) -> Void
    ) async throws -> EditCache {
        progress("提取声音", 0)
        // 解码和识别放在同一个任务里：几十 MB 的声音数据和几百 MB 的识别模型用完就释放，不留到生成视频时
        let rawUtterances = try await Task.detached(priority: .userInitiated) { () async throws -> [Utterance] in
            let pcm = try await AudioDecoder.decode(asset: AVURLAsset(url: input), duration: duration)
            try Task.checkCancellation()
            progress("识别语音（加载模型）", 0.05)
            let asr = try SpeechRecognizer()
            return asr.recognize(pcm) { p in progress("识别语音", 0.05 + p * 0.4) }
        }.value
        try Task.checkCancellation()

        var utterances = rawUtterances
        var summary = ""
        var keywords: [String] = []
        var notes: [String] = []
        // 对上提词稿的句子以提词稿为准，大模型不再改
        var locked = Set<Int>()
        if !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !rawUtterances.isEmpty {
            progress("按提词稿校对", 0.45)
            let r = ScriptAligner.apply(rawUtterances, script: script)
            utterances = r.utterances
            locked = r.matched
            let total = rawUtterances.filter { !$0.tokens.isEmpty }.count
            notes.append(r.tooLong ? "提词稿太长，未按提词稿校对"
                         : "提词稿校对：\(r.matched.count)/\(total) 句对上提词稿，改了 \(r.changed) 句")
        }
        if llm.enabled && !rawUtterances.isEmpty {
            progress("优化文字", 0.46)
            let r = await refine(llm, utterances, locked: locked)
            utterances = r.utterances
            summary = r.summary
            keywords = r.keywords
            notes += r.notes
        }
        let plan = CutPlanner.plan(utterances, duration: duration, settings: settings)

        var aiMarks: [BrollMark] = []
        if !brollItems.isEmpty && !utterances.isEmpty {
            progress("AI 配图", 0.48)
            do {
                aiMarks = try await matchBroll(llm, items: brollItems, utterances: utterances)
            } catch {
                notes.append("AI 配图失败：\(error.localizedDescription)")
            }
        }
        return EditCache(key: "", plan: plan, summary: summary, keywords: keywords,
                         note: notes.joined(separator: "\n"), aiMarks: aiMarks)
    }

    // MARK: - 配图

    struct BrollInput {
        var items: [BrollItem]
        /// 拍摄时按插图按钮记下的（原视频时间）
        var marks: [BrollMark]
        /// 没按按钮时让 AI 决定
        var auto: Bool
    }

    /// AI 插图最长、最短显示多久（秒，原视频时间）
    private static let aiMaxSeconds = 8.0
    private static let aiMinSeconds = 2.0

    /// 让大模型按配图说明挑句子，插图显示整句话的时长
    private static func matchBroll(_ cfg: LlmConfig, items: [BrollItem], utterances: [Utterance]) async throws -> [BrollMark] {
        let sentences = utterances.map { $0.tokens.isEmpty ? "" : TranscriptAligner.lineText($0) }
        let candidates = items.enumerated().filter { !$0.element.caption.isBlank }
        let picks = try await DeepSeek.matchBroll(cfg, captions: candidates.map { $0.element.caption }, sentences: sentences)
        var marks: [BrollMark] = []
        for (c, line) in picks {
            guard candidates.indices.contains(c), sentences.indices.contains(line), !sentences[line].isEmpty else { continue }
            let u = utterances[line]
            let start = u.tokens.first?.start ?? u.start
            let end = min(max(u.end, start + aiMinSeconds), start + aiMaxSeconds)
            marks.append(BrollMark(itemID: candidates[c].element.id, start: start, end: end))
        }
        return marks.sorted { $0.start < $1.start }
    }

    /// 原视频时间 → 成品时间；去掉素材已删除的、太短的，互相重叠的让后一个从前一个结束处开始
    private static func renderInserts(_ marks: [BrollMark], items: [BrollItem], plan: EditPlan) -> [RenderInsert] {
        let timeline = Timeline(keep: plan.keep, speed: plan.speed)
        let total = plan.outputDuration
        var out: [RenderInsert] = []
        for m in marks.sorted(by: { $0.start < $1.start }) {
            guard let item = items.first(where: { $0.id == m.itemID }),
                  FileManager.default.fileExists(atPath: item.url.path) else { continue }
            let start = max(timeline.map(m.start), out.last?.end ?? 0)
            let end = min(timeline.map(m.end), total)
            guard end - start >= 0.3 else { continue }
            out.append(RenderInsert(url: item.url, isVideo: item.isVideo, start: start, end: end))
        }
        return out
    }

    // MARK: - 剪辑结果缓存：生成视频被打断（切后台、被系统关掉）后重试，不用重新识别、重新调大模型

    struct EditCache: Codable {
        var key: String
        var plan: EditPlan
        var summary: String
        var keywords: [String]
        var note: String
        /// AI 决定的插图（原视频时间）
        var aiMarks: [BrollMark] = []
    }

    private static let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("yipai_edit.json")

    /// 同一个录像文件、同样的设置才复用
    private static func cacheKey(input: URL, settings: EditSettings, llm: LlmConfig, script: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: input.path),
              let size = attrs[.size] as? NSNumber,
              let date = attrs[.modificationDate] as? Date,
              let settingsData = try? JSONEncoder().encode(settings) else { return nil }
        let parts = [input.lastPathComponent, size.stringValue, String(date.timeIntervalSince1970),
                     String(decoding: settingsData, as: UTF8.self), llm.enabled ? llm.model : "", script]
        return parts.joined(separator: "\u{1}")
    }

    private static func loadCache() -> EditCache? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? JSONDecoder().decode(EditCache.self, from: data)
    }

    private static func saveCache(_ cache: EditCache) {
        if let data = try? JSONEncoder().encode(cache) { try? data.write(to: cacheURL, options: .atomic) }
    }

    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheURL)
    }

    /// 请大模型纠错并生成概要：
    /// - 对上提词稿的句子（locked）不发去纠错；全对上时只生成概要
    /// - 其余句子每批不超过 1000 字，分批并发；全文作为上下文
    /// - 每句单独对齐，增删字太多的那句保留原文；某批失败只影响那一批
    private static func refine(_ cfg: LlmConfig, _ src: [Utterance], locked: Set<Int>)
        async -> (utterances: [Utterance], summary: String, keywords: [String], notes: [String]) {
        let texts = src.map { $0.tokens.isEmpty ? "" : TranscriptAligner.lineText($0) }
        let full = texts.filter { !$0.isEmpty }.joined(separator: "\n")
        let batches = LlmPlanner.batches(texts, locked: locked)
        let context: String? = (batches.count > 1 || !locked.isEmpty) ? full : nil

        async let summaryTask = summarizeResult(cfg, text: full)
        let results: [Int: Result<[String?], Error>] = await withTaskGroup(of: (Int, Result<[String?], Error>).self) { group in
            for (n, b) in batches.enumerated() {
                let lines = b.map { texts[$0] }
                group.addTask {
                    do { return (n, .success(try await DeepSeek.correct(cfg, lines: lines, context: context))) }
                    catch { return (n, .failure(error)) }
                }
            }
            var all: [Int: Result<[String?], Error>] = [:]
            for await (n, r) in group { all[n] = r }
            return all
        }

        var out = src
        var changed = 0
        var rejected = 0
        var failed = 0
        var firstError: String?
        for (n, b) in batches.enumerated() {
            guard case let .success(lines)? = results[n] else {
                failed += 1
                if firstError == nil, case let .failure(e)? = results[n] { firstError = e.localizedDescription }
                continue
            }
            for (k, i) in b.enumerated() {
                guard let text = lines[k] else { continue }
                if let fixed = TranscriptAligner.apply(src[i], refined: text) {
                    if fixed.tokens != src[i].tokens { changed += 1 }
                    out[i] = fixed
                } else {
                    rejected += 1
                }
            }
        }

        var notes: [String] = []
        let sent = batches.reduce(0) { $0 + $1.count }
        if batches.isEmpty {
            notes.append("文字优化：句子都已按提词稿校对，只生成概要")
        } else if failed == batches.count {
            notes.append("文字优化失败，已用\(locked.isEmpty ? "原识别" : "提词稿校对")结果：\(firstError ?? "")")
        } else {
            var line = "文字优化：校对 \(sent) 句"
            if batches.count > 1 { line += "（分 \(batches.count) 批）" }
            line += "，改了 \(changed) 句"
            if rejected > 0 { line += "，\(rejected) 句改动太大已保留原文" }
            if failed > 0 { line += "，\(failed) 批失败已保留原文：\(firstError ?? "")" }
            notes.append(line)
        }
        var summary = ""
        var keywords: [String] = []
        switch await summaryTask {
        case let .success(s): summary = s.summary; keywords = s.keywords
        case let .failure(e): notes.append("概要生成失败：\(e.localizedDescription)")
        }
        return (out, summary, keywords, notes)
    }

    private static func summarizeResult(_ cfg: LlmConfig, text: String) async -> Result<SummaryResponse, Error> {
        do {
            return .success(try await DeepSeek.summarize(cfg, text: text))
        } catch {
            return .failure(error)
        }
    }

    private static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw PipelineError("没有相册权限：请在 设置 → 一拍成片 → 照片 中允许添加")
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// 把视频里的声音解码成 16kHz 单声道 float PCM（由系统完成重采样）
enum AudioDecoder {
    /// [duration] 用来预先分配好数组，避免边解码边扩容时内存翻倍
    static func decode(asset: AVAsset, duration: Double) async throws -> [Float] {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: SpeechRecognizer.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? PipelineError("无法读取音频") }

        var samples: [Float] = []
        if duration.isFinite && duration > 0 {
            samples.reserveCapacity(Int((duration + 1) * Double(SpeechRecognizer.sampleRate)))
        }
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            chunk.withUnsafeMutableBytes { ptr in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: ptr.baseAddress!)
            }
            samples.append(contentsOf: chunk)
        }
        if reader.status == .failed { throw reader.error ?? PipelineError("音频解码失败") }
        return samples
    }
}
