import AVFoundation
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 配图素材

/// 一张配图（图片或视频），拍之前在「配图」页添加；文件存在 Documents/broll 下
struct BrollItem: Codable, Identifiable, Equatable {
    var id = UUID()
    /// 文件名（相对 BrollStore.directory）
    var file: String
    var isVideo: Bool
    /// 一句话说明，给 AI 判断该插在哪句话上（例如“工厂外景”）
    var caption = ""

    var url: URL { BrollStore.directory.appendingPathComponent(file) }
}

/// 一次插图：素材 + 原视频时间轴上的起止（秒）。拍摄时按住按钮记录，或由 AI 按说明决定
struct BrollMark: Codable, Equatable {
    var itemID: UUID
    var start: Double
    var end: Double
}

enum BrollStore {
    static let directory: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("broll", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 图片统一转成摆正的 JPEG，长边不超过 2160 像素（够 1080p 成品用，省内存）
    static func importImage(_ data: Data) -> BrollItem? {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let maxSide: CGFloat = 2160
        let s = min(1, maxSide / max(image.size.width * image.scale, image.size.height * image.scale))
        let size = CGSize(width: (image.size.width * image.scale * s).rounded(),
                          height: (image.size.height * image.scale * s).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        let name = UUID().uuidString + ".jpg"
        do {
            try jpeg.write(to: directory.appendingPathComponent(name), options: .atomic)
            return BrollItem(file: name, isVideo: false)
        } catch {
            return nil
        }
    }

    static func delete(_ item: BrollItem) {
        try? FileManager.default.removeItem(at: item.url)
    }
}

/// 从相册导入视频：系统给的是临时文件，复制到配图目录
struct BrollMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = BrollStore.directory.appendingPathComponent(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return BrollMovie(url: dest)
        }
    }
}

/// 素材缩略图（图片直接缩小，视频取第一帧）
struct BrollThumb: View {
    let item: BrollItem
    var size: CGFloat = 56
    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            if item.isVideo {
                Image(systemName: "video.fill")
                    .font(.system(size: size * 0.2))
                    .padding(3)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                    .padding(2)
            }
        }
        .task(id: item.id) { image = await Self.load(item, size: size * 3) }
    }

    private static func load(_ item: BrollItem, size: CGFloat) async -> UIImage? {
        if item.isVideo {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: item.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: size, height: size)
            guard let cg = try? await generator.image(at: .zero).image else { return nil }
            return UIImage(cgImage: cg)
        }
        guard let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: size,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - 配图页

struct BrollView: View {
    @EnvironmentObject private var model: AppModel
    @State private var picks: [PhotosPickerItem] = []
    @State private var importing = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("拍摄时按住屏幕下方的「插图」大按钮，画面换成配图，松开回到人像；每按一次按顺序用下一个。声音和字幕不受影响。")
                    Toggle("没按插图按钮时，AI 按说明自动配图", isOn: $model.autoBroll)
                    if model.autoBroll && !model.llm.enabled {
                        Text("AI 自动配图需要先在「设置」里填写大模型密钥").foregroundStyle(.orange)
                    }
                }
                .font(.footnote)

                Section("配图（按使用顺序，可拖动排序）") {
                    if model.brollItems.isEmpty {
                        Text("还没有配图，点右上角「添加」从相册选择图片或视频").foregroundStyle(.secondary)
                    }
                    ForEach($model.brollItems) { $item in
                        HStack(spacing: 10) {
                            Text("\((model.brollItems.firstIndex(of: item) ?? 0) + 1)")
                                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            BrollThumb(item: item)
                            TextField("说明（给 AI 看，如：工厂外景）", text: $item.caption, axis: .vertical)
                                .lineLimit(1...3)
                        }
                    }
                    .onMove { model.brollItems.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { offsets in
                        offsets.map { model.brollItems[$0] }.forEach(BrollStore.delete)
                        model.brollItems.remove(atOffsets: offsets)
                    }
                }
                if importing {
                    HStack { ProgressView(); Text("正在导入…") }
                }
            }
            .navigationTitle("配图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清空") {
                        model.brollItems.forEach(BrollStore.delete)
                        model.brollItems = []
                    }
                    .disabled(model.brollItems.isEmpty)
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    EditButton().disabled(model.brollItems.isEmpty)
                    PhotosPicker(selection: $picks, matching: .any(of: [.images, .videos])) { Text("添加") }
                    Button("完成") { model.screen = .record }
                }
            }
            .onChange(of: picks) { items in
                guard !items.isEmpty else { return }
                picks = []
                Task { await importItems(items) }
            }
        }
    }

    private func importItems(_ items: [PhotosPickerItem]) async {
        importing = true
        defer { importing = false }
        var failed = 0
        for item in items {
            let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
            if isVideo {
                if let movie = try? await item.loadTransferable(type: BrollMovie.self) {
                    model.brollItems.append(BrollItem(file: movie.url.lastPathComponent, isVideo: true))
                } else {
                    failed += 1
                }
            } else if let data = try? await item.loadTransferable(type: Data.self),
                      let added = BrollStore.importImage(data) {
                model.brollItems.append(added)
            } else {
                failed += 1
            }
        }
        if failed > 0 { model.toast = "有 \(failed) 个文件导入失败" }
    }
}

// MARK: - 拍摄时的插图大按钮

/// 放在取景框下方的操作区（不挡提词器和字幕）。按住开始插图，松开结束
struct BrollButton: View {
    /// 下一个要用的素材；nil 表示用完了
    let next: BrollItem?
    let index: Int
    let total: Int
    let onPress: () -> Void
    let onRelease: () -> Void
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 12) {
            if let next {
                BrollThumb(item: next, size: 52)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(next == nil ? "配图已用完" : pressed ? "正在插图…松开结束" : "按住 插图")
                    .font(.title3.bold())
                Text(next == nil ? "共 \(total) 个" : "第 \(index + 1)/\(total) 个" + (next!.caption.isEmpty ? "" : "：\(next!.caption)"))
                    .font(.caption).lineLimit(1)
                    .opacity(0.85)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 76)
        .foregroundStyle(.white)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(next == nil ? Color.gray.opacity(0.4) : pressed ? Color.orange : Color.blue.opacity(0.85))
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard next != nil, !pressed else { return }
                    pressed = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onPress()
                }
                .onEnded { _ in
                    guard pressed else { return }
                    pressed = false
                    onRelease()
                }
        )
    }
}
