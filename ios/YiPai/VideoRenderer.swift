import AVFoundation
import CoreImage
import UIKit
import YiPaiCore

/// 标题：主标题 + 副标题文字，或 PNG 图片（图片优先）
struct TitleSpec {
    var text: String
    var subText: String
    var imageURL: URL?
}

/// 版式参数，与安卓版 CaptionPainter 一致；拍摄预览也用这些值
enum CaptionLayout {
    /// 标题顶部位置（占画面高度比例）
    static let titleTop: CGFloat = 0.08
    static let titleMaxHeight: CGFloat = 0.2
    static let subtitleCenter: CGFloat = 0.8
    /// 开头标题停在画面正中的秒数（平台自动截封面时标题完整、醒目），之后移到顶部
    static let titleHoldSeconds: Double = 5
    static let titleMoveSeconds: Double = 0.5
}

/// 用 AVFoundation 一次导出：裁剪拼接 + 变速（不变调）+ 标题 + 字幕 + 硬件编码。
///
/// 标题和字幕由自定义合成器 [OverlayCompositor] 逐帧画上去，任何时刻内存里只有标题图和“当前这一行”字幕图。
/// （以前每行字幕一个 CATextLayer，交给 AVVideoCompositionCoreAnimationTool：10 分钟的视频有几百个图层，
/// 每层约 0.7MB 位图，导出时内存随时长线性增长，长视频会被系统直接杀掉，表现为 App 闪退。）
enum VideoRenderer {
    static func render(
        input asset: AVAsset,
        output: URL,
        plan: EditPlan,
        title: TitleSpec,
        inserts: [RenderInsert] = [],
        progress: @escaping (Float) -> Void
    ) async throws {
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw PipelineError("视频没有画面")
        }
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let (naturalSize, transform, trackRange) = try await videoTrack.load(.naturalSize, .preferredTransform, .timeRange)

        // 1. 按保留片段拼接
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw PipelineError("无法创建视频轨道")
        }
        let compAudio = audioTrack == nil ? nil :
            composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        let scale: CMTimeScale = 600
        for r in plan.keep {
            let start = CMTime(seconds: r.start, preferredTimescale: scale)
            let end = CMTimeMinimum(CMTime(seconds: r.end, preferredTimescale: scale), trackRange.end)
            guard end > start else { continue }
            let range = CMTimeRange(start: start, end: end)
            try compVideo.insertTimeRange(range, of: videoTrack, at: cursor)
            if let audioTrack, let compAudio {
                try? compAudio.insertTimeRange(range, of: audioTrack, at: cursor)
            }
            cursor = cursor + range.duration
        }

        // 2. 整体变速（导出时用 spectral 算法保持音调）
        if abs(plan.speed - 1) > 0.01 {
            let full = CMTimeRange(start: .zero, duration: composition.duration)
            composition.scaleTimeRange(full, toDuration: CMTimeMultiplyByFloat64(composition.duration, multiplier: 1 / plan.speed))
        }

        // 3. 画面摆正（手机竖拍的视频带旋转标记）
        let (ciTransform, renderSize) = orientation(naturalSize: naturalSize, transform: transform)

        // 4. 配图：视频素材放到另一条视频轨道（变速之后再放，素材按原速播放、不出声）；图片由合成器直接画
        var spans: [InsertSpan] = []
        var brollTrack: AVMutableCompositionTrack?
        var brollCursor = CMTime.zero
        let total = composition.duration
        for ins in inserts {
            let start = CMTime(seconds: ins.start, preferredTimescale: scale)
            var end = CMTimeMinimum(CMTime(seconds: ins.end, preferredTimescale: scale), total)
            guard end > start else { continue }
            guard ins.isVideo else {
                spans.append(InsertSpan(start: start.seconds, end: end.seconds, imageURL: ins.url, transform: .identity))
                continue
            }
            let source = AVURLAsset(url: ins.url)
            guard let track = try? await source.loadTracks(withMediaType: .video).first,
                  let loaded = try? await track.load(.naturalSize, .preferredTransform, .timeRange) else { continue }
            let (size, preferred, range) = loaded
            // 素材比按住的时间短：放完就回到人像
            end = CMTimeMinimum(end, start + range.duration)
            guard end > start else { continue }
            if brollTrack == nil {
                brollTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            }
            guard let brollTrack else { break }
            if start > brollCursor { brollTrack.insertEmptyTimeRange(CMTimeRange(start: brollCursor, end: start)) }
            do {
                try brollTrack.insertTimeRange(CMTimeRange(start: range.start, duration: end - start), of: track, at: start)
            } catch {
                continue
            }
            brollCursor = end
            spans.append(InsertSpan(start: start.seconds, end: end.seconds, imageURL: nil,
                                    transform: orientation(naturalSize: size, transform: preferred).transform))
        }

        // 5. 配图 + 标题 + 字幕由自定义合成器逐帧叠加
        let instruction = OverlayInstruction(
            timeRange: CMTimeRange(start: .zero, duration: total),
            trackID: compVideo.trackID,
            brollTrackID: brollTrack?.trackID,
            inserts: spans,
            transform: ciTransform,
            renderSize: renderSize,
            title: CaptionRenderer.titleImage(title, size: renderSize),
            subtitles: plan.subtitles)
        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = OverlayCompositor.self
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = [instruction]

        // 6. 导出
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw PipelineError("无法创建导出任务")
        }
        export.outputURL = output
        export.outputFileType = .mp4
        export.videoComposition = videoComposition
        export.audioTimePitchAlgorithm = .spectral
        export.shouldOptimizeForNetworkUse = true

        let poll = Task {
            while !Task.isCancelled {
                progress(export.progress)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        defer { poll.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                export.exportAsynchronously { cont.resume() }
            }
        } onCancel: {
            export.cancelExport()
        }
        if export.status != .completed {
            if export.status == .cancelled { throw CancellationError() }
            if (export.error as NSError?)?.code == AVError.Code.operationInterrupted.rawValue {
                throw PipelineError("生成视频时切到了后台或锁屏，被系统中断。请回到本页面点「重试」（不会重新识别）")
            }
            throw export.error ?? PipelineError("导出失败")
        }
    }
}

/// 把带旋转标记的画面摆正：返回 Core Image 坐标下的变换和摆正后的尺寸
private func orientation(naturalSize: CGSize, transform: CGAffineTransform) -> (transform: CGAffineTransform, size: CGSize) {
    let rotated = CGRect(origin: .zero, size: naturalSize).applying(transform)
    let size = CGSize(width: abs(rotated.width).rounded(), height: abs(rotated.height).rounded())
    let fix = transform.concatenating(CGAffineTransform(translationX: -rotated.minX, y: -rotated.minY))
    // fix 用的是左上角为原点的坐标；Core Image 原点在左下角：先翻转、摆正、再翻转回来
    let ci = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: naturalSize.height)
        .concatenating(fix)
        .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height))
    return (ci, size)
}

/// 一处配图，时间为成品时间轴（秒）
struct RenderInsert {
    let url: URL
    let isVideo: Bool
    let start: Double
    let end: Double
}

/// 合成器用的一段配图：图片给 imageURL；视频的画面来自配图轨道，transform 用来摆正
struct InsertSpan {
    let start: Double
    let end: Double
    let imageURL: URL?
    let transform: CGAffineTransform
}

/// 标题位置随时间变化：开头停在画面正中，之后平滑移到顶部（与安卓版 core/TitleMotion.kt 一致）
enum TitleMotion {
    /// 移动进度 0（正中）~ 1（顶部），先加速后减速
    static func progress(_ t: Double) -> Double {
        let x = min(max((t - CaptionLayout.titleHoldSeconds) / CaptionLayout.titleMoveSeconds, 0), 1)
        return x * x * (3 - 2 * x)
    }
}

/// 一段导出所需的全部叠加信息，由 AVFoundation 交给 [OverlayCompositor]
final class OverlayInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    let trackID: CMPersistentTrackID
    let brollTrackID: CMPersistentTrackID?
    let inserts: [InsertSpan]
    /// 原始画面 → 摆正后画面（Core Image 坐标）
    let transform: CGAffineTransform
    let renderSize: CGSize
    let title: CGImage?
    let subtitles: [SubtitleLine]

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, brollTrackID: CMPersistentTrackID?, inserts: [InsertSpan],
         transform: CGAffineTransform, renderSize: CGSize, title: CGImage?, subtitles: [SubtitleLine]) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.brollTrackID = brollTrackID
        self.inserts = inserts
        self.requiredSourceTrackIDs = ([trackID] + (brollTrackID.map { [$0] } ?? [])).map { NSNumber(value: $0) }
        self.transform = transform
        self.renderSize = renderSize
        self.title = title
        self.subtitles = subtitles
    }

    /// 成品时间 t 秒时的配图下标
    func insertIndex(at t: Double) -> Int? {
        inserts.firstIndex { t >= $0.start && t < $0.end }
    }

    /// 成品时间 t 秒时显示的字幕行下标，没有返回 nil
    func lineIndex(at t: Double) -> Int? {
        var lo = 0
        var hi = subtitles.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let l = subtitles[mid]
            if t < l.start { hi = mid - 1 } else if t >= l.end { lo = mid + 1 } else { return mid }
        }
        return nil
    }
}

/// 自定义合成器：摆正画面 → 贴标题 → 贴当前字幕。字幕图只在换行时重画，内存占用与视频长短无关。
/// 可变状态只在串行队列 queue 上访问
final class OverlayCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "yipai.compositor")
    // 不做色彩管理：视频像素原样进出，避免颜色偏移
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    private var cachedLine: Int?
    private var cachedImage: CIImage?
    private var titleImage: CIImage?
    private var titleSource: CGImage?
    private var cachedInsert: Int?
    private var cachedInsertImage: CIImage?

    private static let pixelAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    var sourcePixelBufferAttributes: [String: any Sendable]? { Self.pixelAttributes }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { Self.pixelAttributes }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            autoreleasepool {
                do {
                    request.finish(withComposedVideoFrame: try compose(request))
                } catch {
                    request.finish(with: error)
                }
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}

    private func compose(_ request: AVAsynchronousVideoCompositionRequest) throws -> CVPixelBuffer {
        guard let ins = request.videoCompositionInstruction as? OverlayInstruction,
              let source = request.sourceFrame(byTrackID: ins.trackID),
              let out = request.renderContext.newPixelBuffer() else {
            throw PipelineError("合成画面失败")
        }
        let size = ins.renderSize
        let bounds = CGRect(origin: .zero, size: size)
        let t = request.compositionTime.seconds
        var image = CIImage(cvPixelBuffer: source).transformed(by: ins.transform)

        // 配图全屏盖住人像（等比铺满、居中裁切）
        if let k = ins.insertIndex(at: t) {
            let span = ins.inserts[k]
            if let url = span.imageURL {
                if cachedInsert != k {
                    cachedInsert = k
                    // 图片只解码、缩放一次，之后每帧直接用
                    cachedInsertImage = CIImage(contentsOf: url)
                        .flatMap { context.createCGImage(Self.fill($0, size: size), from: bounds) }
                        .map { CIImage(cgImage: $0) }
                }
                if let still = cachedInsertImage { image = still }
            } else if let id = ins.brollTrackID, let frame = request.sourceFrame(byTrackID: id) {
                image = Self.fill(CIImage(cvPixelBuffer: frame).transformed(by: span.transform), size: size)
            }
        }

        if let cg = ins.title {
            if titleSource !== cg {
                titleSource = cg
                titleImage = CIImage(cgImage: cg)
            }
            let h = CGFloat(cg.height)
            let centerTop = (size.height - h) / 2
            let finalTop = size.height * CaptionLayout.titleTop
            let top = centerTop + (finalTop - centerTop) * CGFloat(TitleMotion.progress(t))
            let x = ((size.width - CGFloat(cg.width)) / 2).rounded()
            let y = (size.height - top - h).rounded()
            if let title = titleImage {
                image = title.transformed(by: CGAffineTransform(translationX: x, y: y)).composited(over: image)
            }
        }

        if let idx = ins.lineIndex(at: t) {
            if cachedLine != idx {
                cachedLine = idx
                cachedImage = CaptionRenderer.subtitleImage(ins.subtitles[idx].text, size: size)
                    .map { CIImage(cgImage: $0.image).transformed(by: CGAffineTransform(translationX: $0.origin.x, y: $0.origin.y)) }
            }
            if let sub = cachedImage { image = sub.composited(over: image) }
        }

        CVBufferPropagateAttachments(source, out)
        image = image.composited(over: CIImage(color: .black).cropped(to: bounds))
        context.render(image.cropped(to: bounds), to: out, bounds: bounds, colorSpace: nil)
        return out
    }
}

extension OverlayCompositor {
    /// 等比缩放铺满 size，居中裁切
    static func fill(_ image: CIImage, size: CGSize) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0, e.width.isFinite, e.height.isFinite else { return image }
        let s = max(size.width / e.width, size.height / e.height)
        return image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .transformed(by: CGAffineTransform(translationX: (size.width - e.width * s) / 2, y: (size.height - e.height * s) / 2))
            .cropped(to: CGRect(origin: .zero, size: size))
    }
}

/// 画标题和字幕图（scale = 1，单位为像素）。返回的位置都是 Core Image 坐标（原点在左下角）。
enum CaptionRenderer {
    /// 标题图（已按最终显示大小渲染）；没有标题返回 nil
    static func titleImage(_ title: TitleSpec, size: CGSize) -> CGImage? {
        if let url = title.imageURL, let image = UIImage(contentsOfFile: url.path), image.size.width > 0, image.size.height > 0 {
            let maxW = size.width * 0.9
            let maxH = size.height * CaptionLayout.titleMaxHeight
            let s = min(maxW / image.size.width, maxH / image.size.height)
            let w = max((image.size.width * s).rounded(), 1)
            let h = max((image.size.height * s).rounded(), 1)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { _ in
                image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            }.cgImage
        }
        return TitleArt.render(main: title.text, sub: title.subText, canvasWidth: size.width)?.cgImage
    }

    /// 一行字幕的图和它左下角的位置：白字黑描边，第一行文字的中线在画面高度 80% 处，最多两行
    static func subtitleImage(_ text: String, size: CGSize) -> (image: CGImage, origin: CGPoint)? {
        let fontSize = size.width * 0.058
        let font = UIFont.boldSystemFont(ofSize: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .strokeColor: UIColor.black,
            .strokeWidth: -4.0, // 负值 = 描边 + 填充
            .paragraphStyle: paragraph,
        ]
        let width = (size.width * 0.9).rounded()
        let height = (font.lineHeight * 2.4).rounded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            ctx.cgContext.setShadow(offset: .zero, blur: 4, color: UIColor.black.withAlphaComponent(0.8).cgColor)
            (text as NSString).draw(
                with: CGRect(x: 0, y: 0, width: width, height: font.lineHeight * 2.2),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attributes, context: nil)
        }
        guard let cg = image.cgImage else { return nil }
        let top = size.height * CaptionLayout.subtitleCenter - font.lineHeight / 2
        let origin = CGPoint(x: ((size.width - width) / 2).rounded(), y: (size.height - top - height).rounded())
        return (cg, origin)
    }
}
