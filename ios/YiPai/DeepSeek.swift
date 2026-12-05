import Foundation

/// 用户在设置里填写的大模型接口（DeepSeek，也兼容其他 OpenAI 格式的接口）
struct LlmConfig: Codable, Equatable {
    var apiKey = ""
    var baseUrl = "https://api.deepseek.com"
    var model = "deepseek-chat"

    var enabled: Bool { !apiKey.trimmingCharacters(in: .whitespaces).isEmpty }
}

/// 概要和关键字
struct SummaryResponse {
    var summary: String
    var keywords: [String]
}

enum DeepSeek {
    private static let correctPrompt = """
    你是中文短视频的字幕校对助手。输入是语音识别的结果，说话人口音很重，识别有很多明显不通顺的错字、同音字、近音字。
    请根据上下文猜测说话人真正想说的话，把读起来不通顺、意思不对的地方都改过来，宁可多改，不要放过明显的错字。
    输入是要校对的行组成的 JSON 数组；或者是 {"context":"全文","lines":[...]}，context 是整段口播（可能含已校对好的部分），只用来理解上下文，只校对并返回 lines。
    规则：
    1. 以“一个字换一个字”为主，字数尽量与原文相同；识别明显多字、漏字时可以增删一两个字，但不要改写句子、不要调换语序、不要合并或拆分行。
    2. 保留原有的标点；语气词（嗯、呃、啊）原样保留，不要删除。
    3. 行数和顺序必须与输入的 lines 一致，没有错的行原样返回。
    只输出 JSON：{"lines":["..."]}
    """

    private static let summaryPrompt = """
    你是中文短视频的运营助手。输入是一段口播的文字（语音识别结果，可能有少量错字）。
    请给出：
    - summary：内容概要，一两句话，适合作为短视频发布文案（60 字以内）
    - keywords：3 到 6 个关键字（不带 # 号）
    只输出 JSON：{"summary":"...","keywords":["..."]}
    """

    /// 纠错；context 为全文（分批或部分行已按提词稿校对时传），返回与 lines 一一对应，某行为 nil 表示模型没返回
    static func correct(_ cfg: LlmConfig, lines: [String], context: String?) async throws -> [String?] {
        let input: Any
        if let context {
            input = ["context": context, "lines": lines] as [String: Any]
        } else {
            input = lines
        }
        let userContent = String(data: try JSONSerialization.data(withJSONObject: input), encoding: .utf8) ?? "[]"
        let json = try await call(cfg, system: correctPrompt, user: userContent, maxTokens: 8000)
        let arr = json["lines"] as? [Any] ?? []
        return (0..<lines.count).map { i in i < arr.count ? arr[i] as? String : nil }
    }

    private static let brollPrompt = """
    你是中文短视频的剪辑助手。输入 JSON：sentences 是口播按句排列（下标从 0 开始，空字符串表示该句无内容），captions 是若干配图素材的说明（下标从 0 开始）。
    请为每个素材挑一句最贴合其说明的句子，画面会在这句话期间换成该素材。
    规则：
    1. 每个素材最多用一次；不同素材选不同的句子；实在没有相关句子的素材不要选。
    2. 不要选第一句（开头要露脸）。
    3. 尽量让素材均匀分布在整段口播里。
    只输出 JSON：{"inserts":[{"caption":0,"sentence":5}]}
    """

    /// AI 配图：返回 (素材下标, 句子下标)
    static func matchBroll(_ cfg: LlmConfig, captions: [String], sentences: [String]) async throws -> [(Int, Int)] {
        let input: [String: Any] = ["sentences": sentences, "captions": captions]
        let userContent = String(data: try JSONSerialization.data(withJSONObject: input), encoding: .utf8) ?? "{}"
        let json = try await call(cfg, system: brollPrompt, user: userContent, maxTokens: 1000)
        let arr = json["inserts"] as? [[String: Any]] ?? []
        var usedCaptions = Set<Int>()
        var usedSentences = Set<Int>()
        var out: [(Int, Int)] = []
        for entry in arr {
            guard let c = (entry["caption"] as? NSNumber)?.intValue,
                  let line = (entry["sentence"] as? NSNumber)?.intValue,
                  !usedCaptions.contains(c), !usedSentences.contains(line) else { continue }
            usedCaptions.insert(c)
            usedSentences.insert(line)
            out.append((c, line))
        }
        return out
    }

    /// 概要和关键字
    static func summarize(_ cfg: LlmConfig, text: String) async throws -> SummaryResponse {
        let json = try await call(cfg, system: summaryPrompt, user: text, maxTokens: 500)
        let keywords = (json["keywords"] as? [String] ?? [])
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) }
            .filter { !$0.isEmpty }
        let summary = (json["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return SummaryResponse(summary: summary, keywords: keywords)
    }

    private static func call(_ cfg: LlmConfig, system: String, user: String, maxTokens: Int) async throws -> [String: Any] {
        let body: [String: Any] = [
            "model": cfg.model.isEmpty ? "deepseek-chat" : cfg.model,
            "temperature": 0.3,
            "max_tokens": maxTokens,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        var base = cfg.baseUrl.trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = "https://api.deepseek.com" }
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/chat/completions") else { throw PipelineError("接口地址不正确") }

        var req = URLRequest(url: url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + cfg.apiKey.trimmingCharacters(in: .whitespaces), forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw PipelineError("大模型接口返回 \(code)：\(text.prefix(120))")
        }
        return try parseContent(data)
    }

    static func parseContent(_ data: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              var content = message["content"] as? String else { throw PipelineError("大模型返回格式不对") }
        content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        for fence in ["```json", "```"] where content.hasPrefix(fence) { content.removeFirst(fence.count) }
        if content.hasSuffix("```") { content.removeLast(3) }
        guard let json = try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] else {
            throw PipelineError("大模型返回格式不对")
        }
        return json
    }
}
