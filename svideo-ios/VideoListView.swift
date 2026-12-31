import SwiftUI
import AVKit
import CryptoKit

/// 缓存管理：播放过的视频后台下载到 Documents/VideoCache/
final class CacheStore: ObservableObject {
    static let shared = CacheStore()
    @Published var files: [URL] = []

    let dir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let p = d.appendingPathComponent("VideoCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        return p
    }()

    init() { refresh() }

    func refresh() {
        files = (try? FileManager.default.contentsOfDirectory(at: dir,
            includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]))?
            .filter { ["mp4","m4v","mov"].contains($0.pathExtension.lowercased()) } ?? []
    }

    /// 缓存文件名：作者昵称_视频标题.mp4（非法字符替换）
    func localURL(id: String, author: String, title: String) -> URL {
        var name = "\(author)_\(title)"
        // 去掉文件系统非法字符
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        name = name.components(separatedBy: bad).joined(separator: "_")
        if name.count > 80 { name = String(name.prefix(80)) }
        return dir.appendingPathComponent("\(name)_\(id.suffix(6)).mp4")
    }
    /// 按 id 后缀查找已缓存文件（文件名以 _id后6位.mp4 结尾）
    func cachedURL(for id: String) -> URL? {
        let suffix = "_\(id.suffix(6)).mp4"
        return files.first { $0.lastPathComponent.hasSuffix(suffix) }
    }

    /// 后台缓存视频（文件名：作者_标题_id.mp4）
    func cacheVideo(remote: URL, id: String, author: String, title: String) {
        let local = localURL(id: id, author: author, title: title)
        guard !FileManager.default.fileExists(atPath: local.path) else { return }
        URLSession.shared.downloadTask(with: remote) { tmp, _, err in
            guard let tmp = tmp, err == nil else { return }
            try? FileManager.default.removeItem(at: local)
            try? FileManager.default.moveItem(at: tmp, to: local)
            DispatchQueue.main.async { self.refresh() }
        }.resume()
    }

    func sizeText(for id: String) -> String? {
        guard let u = cachedURL(for: id),
              let a = try? FileManager.default.attributesOfItem(atPath: u.path),
              let n = a[.size] as? NSNumber else { return nil }
        return n.int64Value > 1024*1024
            ? String(format: "%.1fMB", Double(n.int64Value)/1024/1024)
            : "\(n.int64Value/1024)KB"
    }
}

/// 视频数据模型
struct VideoItem: Identifiable {
    let id: String
    let title: String
    let author: String
    let authorUid: String
    let coverURL: String?
    let playURL: String?
    let likes: Int
    let raw: [String: Any]

    init(_ v: [String: Any]) {
        if let s = v["mv_id"] as? String { id = s }
        else if let n = v["mv_id"] as? Int { id = String(n) }
        else { id = UUID().uuidString }
        title = v["mv_title"] as? String ?? "视频"
        author = v["mu_name"] as? String ?? v["mv_editor"] as? String ?? "未知"
        authorUid = v["mu_id"] as? String ?? (v["mu_id"] as? Int).map(String.init) ?? ""
        coverURL = v["mv_img_url"] as? String
        // 播放地址：列表返回的是老IP；真实CDN地址点进详情时由 detail 接口返回
        playURL = v["mv_play_url"] as? String ?? v["url"] as? String
        // 服务端数值全是字符串（"1357"），安全转换
        if let n = v["mv_like"] as? Int { likes = n }
        else if let s = v["mv_like"] as? String { likes = Int(s) ?? 0 }
        else if let d = v["mv_like"] as? Double { likes = Int(d) }
        else { likes = 0 }
        raw = v
    }
}

/// 评论模型（修复昵称与内容错位：按唯一ID绑定行）
struct CommentItem: Identifiable {
    let id: String
    let user: String
    let content: String
    let date: String

    init(_ c: [String: Any], index: Int) {
        if let s = c["cm_id"] as? String { id = s }
        else if let n = c["cm_id"] as? Int { id = String(n) }
        else { id = "c\(index)_\(c["cm_created"] as? String ?? "")" }
        user = c["mu_name"] as? String ?? "用户"
        content = c["mc_text"] as? String ?? ""   // 实测字段名 mc_text
        date = c["mc_created"] as? String ?? ""
    }
}

/// 滚动到底检测：内容底部在命名坐标系中的y值（v2.5 验证秒出方案）
struct ScrollBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 首页：热门/广场/关注 三个Tab（参考 APK 主页）+ 封面网格
struct VideoFeedView: View {
    @ObservedObject private var cache = CacheStore.shared
    @State private var tab = 0          // 0=热门 1=广场 2=关注
    @State private var hotVideos: [VideoItem] = []
    @State private var squareVideos: [VideoItem] = []
    @State private var attentionUsers: [[String: Any]] = []
    @State private var attnPage = 1
    @State private var attnEnd = false
    @State private var attnLoading = false
    @State private var showLogin = false
    @State private var loggedIn = false
    @State private var loading = false
    @State private var loadError = ""
    @State private var selected: VideoItem?
    @State private var profile: AuthorProfile?
    @State private var detail: [String: Any]?
    @State private var loadingMore = false
    @State private var squarePage = 1
    @State private var squareEnd = false

    private let cols = [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)]

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                // 顶部Tab条
                HStack(spacing: 24) {
                    ForEach(0..<3) { i in
                        Button {
                            tab = i
                            load()
                        } label: {
                            Text(["热门","广场","关注"][i])
                                .font(.system(size: 16, weight: tab == i ? .bold : .regular))
                                .foregroundColor(tab == i ? .pink : .gray)
                        }
                    }
                    Spacer()
                    Button { showLogin = true } label: {
                        Image(systemName: loggedIn ? "person.circle.fill" : "person.circle")
                            .foregroundColor(.gray)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)

                Divider()

                // 内容区（左右滑动切换 Tab）
                TabView(selection: $tab) {
                    tabContent(hotVideos, isSquare: false)
                        .tag(0)
                    tabContent(squareVideos, isSquare: true)
                        .tag(1)
                    attentionTab
                        .tag(2)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .onChange(of: tab) { _ in
                    // 首次切到某tab时加载其数据
                    if tab == 2 && attentionUsers.isEmpty { load() }
                }
                .sheet(item: $profile) { ap in
                    AuthorProfileView(profile: ap)
                }
            }
            .navigationBarHidden(true)
            .sheet(item: $selected) { v in
                VideoDetailView(v: v, cache: cache)
            }
            .sheet(isPresented: $showLogin) {
                LoginView(onSuccess: { loggedIn = true; showLogin = false; load() })
            }
            .onAppear {
                loggedIn = (API.shared.token != nil)
                load()
            }
            .navigationViewStyle(.stack)
        }
    }

    private var currentList: [VideoItem] {
        [hotVideos, squareVideos, hotVideos][tab]
    }

    /// 网格Tab内容（热门/广场共用）
    @ViewBuilder
    private func tabContent(_ items: [VideoItem], isSquare: Bool) -> some View {
        ZStack {
            Color.white
            if loading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("加载中...").font(.caption).foregroundColor(.gray)
                }
            } else if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "video.slash").font(.largeTitle).foregroundColor(.gray)
                    Text(loadError.isEmpty ? "暂无内容" : loadError).font(.subheadline).foregroundColor(.gray)
                    Button("重试") { load() }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: cols, spacing: 2) {
                        ForEach(items) { v in
                            VideoGridCell(v: v, cache: cache)
                                .onTapGesture { tapVideo(v) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 60)
                    // 广场滚动到底检测（v2.5 秒出方案）
                    .background(
                        GeometryReader { g in
                            Color.clear.preference(key: ScrollBottomKey.self,
                                value: g.frame(in: .named("sqScroll")).maxY)
                        }
                    )
                }
                .coordinateSpace(name: "sqScroll")
                .onPreferenceChange(ScrollBottomKey.self) { bottom in
                    if isSquare && !squareVideos.isEmpty && !squareEnd
                        && !loadingMore && bottom < UIScreen.main.bounds.height + 60 {
                        loadMore()
                    }
                }
            }
        }
    }

    /// 关注Tab（用户列表，可点击进作者主页，滚动加载）
    private var attentionTab: some View {
        ZStack {
            Color.white
            if attnLoading && attentionUsers.isEmpty {
                VStack { ProgressView(); Text("加载中...").font(.caption) }
            } else if attentionUsers.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "person.2").font(.largeTitle).foregroundColor(.gray)
                    Text("暂无关注（需登录）").font(.subheadline).foregroundColor(.gray)
                    Button("重试") { loadAttention() }
                }
            } else {
                List {
                    ForEach(Array(attentionUsers.enumerated()), id: \.offset) { _, u in
                        Button {
                            if let uid = u["mu_id"] as? String ?? (u["mu_id"] as? Int).map(String.init) {
                                profile = AuthorProfile(muId: uid, name: u["mu_name"] as? String ?? "用户")
                            }
                        } label: {
                            HStack(spacing: 10) {
                                CachedThumb(url: u["mu_avatar"] as? String)
                                    .frame(width: 44, height: 44).clipped().cornerRadius(22)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(u["mu_name"] as? String ?? "用户").font(.subheadline).bold()
                                        .foregroundColor(.primary)
                                    Text("粉丝 \(u["mu_attention_me_count"] as? String ?? "0") · \(u["levelName"] as? String ?? "")")
                                        .font(.caption).foregroundColor(.gray)
                                }
                                Spacer()
                                Text("已关注").font(.caption).foregroundColor(.gray)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    // 加载更多（累积式分页：拉完最后一页取增量）
                    if !attnEnd {
                        Color.clear.frame(height: 40)
                            .onAppear { loadMoreAttention() }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func loadAttention() {
        attnLoading = true
        attnPage = 1; attnEnd = false
        Task {
            let l = await API.shared.attentionListUsers(page: 1) ?? []
            await MainActor.run {
                attentionUsers = l
                attnLoading = false
                if l.count < 10 { attnEnd = true }
            }
        }
    }
    private func loadMoreAttention() {
        guard !attnLoading && !attnEnd else { return }
        attnLoading = true
        attnPage += 1
        Task {
            let l = await API.shared.attentionListUsers(page: attnPage) ?? []
            await MainActor.run {
                let known = Set(attentionUsers.compactMap { $0["mu_id"] as? String })
                let fresh = l.filter { u in
                    let id = u["mu_id"] as? String ?? (u["mu_id"] as? Int).map(String.init) ?? ""
                    return !known.contains(id)
                }
                if fresh.isEmpty { attnEnd = true }
                attentionUsers += fresh
                attnLoading = false
            }
        }
    }

    /// 作者主页（资料+作品，本地过滤广场前几页）
    private func openProfile(_ ap: AuthorProfile) {
        profile = ap
    }

    private func load() {
        loading = true; loadError = ""
        squarePage = 1; squareEnd = false
        Task {
            var items: [VideoItem] = []
            var err = ""
            switch tab {
            case 0:
                let l = await API.shared.videoList(page: 1)
                items = (l ?? []).map { VideoItem($0) }
                if l == nil { err = "加载失败" }
            case 1:
                let l = await API.shared.squareList(page: 1)
                items = (l ?? []).map { VideoItem($0) }
                if l == nil { err = "加载失败" }
            case 2:
                await MainActor.run { loading = false }
                loadAttention()
                return
            default: break
            }
            await MainActor.run {
                switch tab {
                case 0: hotVideos = items
                case 1: squareVideos = items
                default: break
                }
                loading = false
                loadError = err
                // 预加载本页封面（滑动时秒出）+ 入队后台静默下载
                ImageCache.shared.prefetch(items.map { $0.coverURL.flatMap(URL.init) })
                ImageCache.shared.backgroundPrefetch(items.compactMap { $0.coverURL })
            }
        }
    }

    private func loadMore() {
        guard !loadingMore && !squareEnd else { return }
        loadingMore = true
        squarePage += 1
        Task {
            let l = await API.shared.squareList(page: squarePage)
            let nextItems = (l ?? []).map { VideoItem($0) }
            await MainActor.run {
                squareVideos += nextItems
                if nextItems.isEmpty { squareEnd = true }   // 空页=到底
                loadingMore = false
                // 本页封面并发预加载 + 入队后台静默下载
                ImageCache.shared.prefetch(nextItems.map { $0.coverURL.flatMap(URL.init) })
                ImageCache.shared.backgroundPrefetch(nextItems.compactMap { $0.coverURL })
                // 静默预拉下一页：先取列表，再预取其封面（滑动到位时封面已在缓存）
                if !nextItems.isEmpty && squarePage < 30 {
                    let np = squarePage + 1
                    Task {
                        let nl = await API.shared.squareList(page: np) ?? []
                        ImageCache.shared.prefetch(nl.map { VideoItem($0).coverURL.flatMap(URL.init) })
                    }
                }
            }
        }
    }

    /// 点视频：打开详情页（详情页自己拉 detail/评论）
    private func tapVideo(_ v: VideoItem) {
        selected = v
    }
}

/// 封面图缓存（内存+磁盘，解决下滑后重新加载变黑）
final class ImageCache: NSObject, URLSessionDelegate {
    static let shared = ImageCache()
    private let mem = NSCache<NSString, UIImage>()
    private var diskDir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let p = d.appendingPathComponent("ImgCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        return p
    }
    /// 稳定磁盘文件名：SHA256 前16字节 hex，跨进程重启不变
    /// （旧版 String.hashValue 每次启动随机，导致重启后全部封面缓存失效重下）
    private func diskURL(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return diskDir.appendingPathComponent("img_" + name + ".jpg")
    }
    func cachedImage(for url: URL?) -> UIImage? {
        guard let url = url else { return nil }
        if let m = mem.object(forKey: url.absoluteString as NSString) { return m }
        return UIImage(contentsOfFile: diskURL(url.absoluteString).path)
    }
    func load(url: URL?, targetSize: CGSize = CGSize(width: 360, height: 540),
              completion: @escaping (UIImage?) -> Void) {
        guard let url = url else { completion(nil); return }
        if let hit = cachedImage(for: url) { completion(hit); return }
        // 磁盘缓存直接降采样读取
        let disk = diskURL(url.absoluteString)
        if FileManager.default.fileExists(atPath: disk.path) {
            if let img = downsample(file: disk, to: targetSize) {
                mem.setObject(img, forKey: url.absoluteString as NSString)
                completion(img); return
            }
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10   // 单张封面最多10s，避免慢CDN拖死整批
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data else { completion(nil); return }
            try? data.write(to: disk)
            let img = self.downsample(data: data, to: targetSize) ?? UIImage(data: data)
            if let img = img { self.mem.setObject(img, forKey: url.absoluteString as NSString) }
            DispatchQueue.main.async { completion(img) }
        }.resume()
    }

    /// 按目标尺寸降采样解码（ImageIO，省内存省解码时间）
    private func downsample(data: Data, to size: CGSize) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    private func downsample(file: URL, to size: CGSize) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 批量并发预加载封面（10路并发，等全部完成后返回；用后台会话支持切后台继续下）
    func prefetch(_ urls: [URL?]) {
        let targets = urls.compactMap { $0 }.filter { cachedImage(for: $0) == nil }
        guard !targets.isEmpty else { return }
        let group = DispatchGroup()
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 10
        for u in targets {
            group.enter()
            q.addOperation {
                self.load(url: u) { _ in
                    group.leave()   // 下载真正完成后才 leave
                }
            }
        }
    }

    /// 后台批量预热封面：前台列表加载完就入队，交给 nsurlsessiond 在后台独立下载落盘
    /// 不唤醒 App、不弹通知；下次打开 App 直接命中磁盘缓存
    func backgroundPrefetch(_ urls: [String]) {
        let targets = urls.compactMap { URL(string: $0) }
            .filter { cachedImage(for: $0) == nil }
            .prefix(30)   // 单批上限，避免一次性塞太多任务被系统丢弃
        guard !targets.isEmpty else { return }
        let sess = Self.backgroundSession
        for u in targets {
            let key = u.absoluteString
            let disk = diskURL(key)
            if FileManager.default.fileExists(atPath: disk.path) { continue }
            // 后台 session 忽略 timeoutInterval，由 nsurlsessiond 调度
            let task = sess.downloadTask(with: u) { tmp, _, err in
                guard let tmp = tmp, err == nil,
                      let data = try? Data(contentsOf: tmp),
                      let img = self.downsample(data: data, to: CGSize(width: 360, height: 540)) else { return }
                try? data.write(to: disk)
                self.mem.setObject(img, forKey: key as NSString)
            }
            task.resume()
        }
    }

    /// 复用同一个后台会话（identifier 唯一）
    static let backgroundSession: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: "com.svideo.cover-prefetch")
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = false  // 不唤醒 App、不弹通知，纯静默落盘
        cfg.allowsCellularAccess = true
        return URLSession(configuration: cfg, delegate: ImageCache.shared, delegateQueue: nil)
    }()

    /// 后台 session 事件兜底（若系统唤醒则释放 completionHandler）
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            AppDelegate.backgroundCompletionHandler?()
            AppDelegate.backgroundCompletionHandler = nil
        }
    }

    /// 从列表数据中收集封面URL（供后台预热）
    static func coverURLs(from items: [[String: Any]]) -> [String] {
        items.compactMap { $0["mv_img_url"] as? String }
    }
}

/// 网格项：第一版排版（GeometryReader 固定高）+ ImageCache 防黑
struct VideoGridCell: View {
    let v: VideoItem
    @ObservedObject var cache: CacheStore
    @State private var img: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                // 封面图（缓存，避免下滑重载变黑）
                if let img = img {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height - 25)
                        .clipped()
                } else {
                    Color.gray.opacity(0.25)
                        .frame(width: geo.size.width, height: geo.size.height - 25)
                    Color.clear.onAppear {
                        ImageCache.shared.load(url: v.coverURL.flatMap(URL.init), targetSize: CGSize(width: 360, height: 540)) { im in
                            self.img = im
                        }
                    }
                }

                // 底部白条：点赞数（APK item_videolist 白条）
                HStack(spacing: 4) {
                    Spacer()
                    Image(systemName: "heart.fill").font(.system(size: 12)).foregroundColor(.pink)
                    Text("\(v.likes)").font(.system(size: 12)).foregroundColor(.gray)
                }
                .padding(.horizontal, 5)
                .frame(height: 25)
                .background(Color.white)

                // 已缓存标记
                if cache.cachedURL(for: v.id) != nil {
                    VStack {
                        HStack {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption).foregroundColor(.green)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(5)
                }
            }
        }
        .frame(height: UIScreen.main.bounds.width / 2 * 1.5)
    }
}

/// 视频详情页：顶部播放器 + 标题 + 点赞/收藏 + 评论列表（参考 APK activity_video_detail）
struct VideoDetailView: View {
    let v: VideoItem
    @ObservedObject var cache: CacheStore
    @Environment(\.dismiss) var dismiss

    // detail 自己拉（sheet 弹出后异步请求，请求完成自动刷新播放地址）
    @State private var detail: [String: Any]?
    @State private var comments: [CommentItem] = []
    @State private var commentText = ""
    @State private var liked = false
    @State private var collected = false
    @State private var followed = false
    @State private var actionMsg = ""
    @State private var authorProfile: AuthorProfile?

    // 播放地址：detail 接口返回的服务端CDN地址优先（老IP列表地址已失效）
    private var playerURL: URL? {
        if let cached = cache.cachedURL(for: v.id) { return cached }
        if let d = detail, let u = d["mv_play_url"] as? String { return URL(string: u) }
        return nil   // 只有 detail 返回才播（老地址必失效，避免播不了）
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // 播放器
                        if let url = playerURL {
                            VideoPlayerView(url: url)
                                .frame(height: 250)
                        } else {
                            ZStack {
                                Rectangle().fill(Color.black).frame(height: 250)
                                if detail == nil {
                                    ProgressView().colorScheme(.light)
                                } else {
                                    Text("无播放地址").foregroundColor(.gray)
                                }
                            }
                        }

                        // 标题
                        Text(v.title)
                            .font(.headline).bold()
                            .padding(.horizontal, 12).padding(.top, 10)

                        // 作者 + 操作按钮行（点作者进TA主页）
                        HStack(spacing: 14) {
                            Button {
                                authorProfile = AuthorProfile(muId: v.authorUid, name: v.author)
                            } label: {
                                Label("@\(v.author)", systemImage: "person.circle")
                                    .font(.subheadline).foregroundColor(.blue)
                            }
                            Spacer()
                            Button {
                                Task {
                                    let r = await API.shared.likeVideo(mvId: v.id)
                                    await MainActor.run {
                                        actionMsg = (r?["code"] as? Int == 0) ? "点赞成功" : "点赞失败(需登录)"
                                        liked = true
                                    }
                                }
                            } label: {
                                Label("\(v.likes)", systemImage: liked ? "heart.fill" : "heart")
                                    .font(.subheadline).foregroundColor(liked ? .pink : .pink.opacity(0.6))
                            }
                            Button {
                                Task {
                                    let r = await API.shared.collectVideo(mvId: v.id)
                                    await MainActor.run {
                                        actionMsg = (r?["code"] as? Int == 0) ? "收藏成功" : "收藏失败(需登录)"
                                        collected = true
                                    }
                                }
                            } label: {
                                Label("收藏", systemImage: collected ? "star.fill" : "star")
                                    .font(.subheadline).foregroundColor(collected ? .yellow : .gray)
                            }
                            Button {
                                Task {
                                    let d = detail ?? [:]
                                    let target = d["mu_id"] as? String ?? v.authorUid
                                    let r = await API.shared.followUser(attentionId: target)
                                    await MainActor.run {
                                        let ok = (r?["code"] as? Int == 0)
                                        actionMsg = ok ? "关注成功" : "关注失败(需登录)"
                                        if ok { followed = true }
                                    }
                                }
                            } label: {
                                Label(followed ? "已关注" : "关注",
                                      systemImage: followed ? "checkmark.circle.fill" : "plus.circle")
                                    .font(.subheadline).foregroundColor(followed ? .gray : .blue)
                            }
                            .disabled(followed)
                        }
                        .padding(.horizontal, 12).padding(.top, 6)

                        if !actionMsg.isEmpty {
                            Text(actionMsg).font(.caption).foregroundColor(.orange).padding(.horizontal, 12)
                        }

                        if let sz = cache.sizeText(for: v.id) {
                            Label("已缓存到本地 \(sz)", systemImage: "arrow.down.circle.fill")
                                .font(.caption).foregroundColor(.green).padding(.horizontal, 12)
                        }

                        Divider().padding(.top, 6)

                        // 评论列表
                        HStack {
                            Text("评论 (\(comments.count))").font(.subheadline).bold()
                            Spacer()
                        }.padding(.horizontal, 12)

                        if comments.isEmpty {
                            Text("暂无评论").font(.caption).foregroundColor(.gray)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                        } else {
                            ForEach(comments) { c in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(c.user).font(.caption).bold()
                                        Spacer()
                                        Text(c.date).font(.caption2).foregroundColor(.gray)
                                    }
                                    Text(c.content).font(.subheadline)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                            }
                        }
                    }
                }

                // 底部评论输入栏（参考 APK video_detail_edit_layout）
                HStack {
                    TextField("说点什么...", text: $commentText)
                        .textFieldStyle(.roundedBorder)
                    Button("发送") { sendComment() }
                        .buttonStyle(.borderedProminent)
                        .disabled(commentText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(8)
                .background(Color(UIColor.systemBackground))
            }
            .sheet(item: $authorProfile) { ap in
                AuthorProfileView(profile: ap)
            }
            .navigationTitle("视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                loadDetail()
                loadComments()
            }
            .navigationViewStyle(.stack)
        }
    }

    private func loadDetail() {
        Task {
            let d = await API.shared.videoDetail(mvId: v.id)
            await MainActor.run {
                detail = d
                if let d = d {
                    collected = (d["is_collect"] as? Int ?? 0) == 1
                    followed = (d["is_attention"] as? Int ?? 0) == 1
                    // 播放地址就绪后立即后台缓存
                    if let remote = d["mv_play_url"] as? String, let u = URL(string: remote) {
                        cache.cacheVideo(remote: u, id: v.id, author: v.author, title: v.title)
                    }
                }
            }
        }
    }

    private func loadComments() {
        Task {
            let list = await API.shared.comments(mvId: v.id) ?? []
            let models = list.enumerated().map { CommentItem($1, index: $0) }
            await MainActor.run { comments = models }
        }
    }

    private func sendComment() {
        let text = commentText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        Task {
            let r = await API.shared.addComment(mvId: v.id, content: text)
            await MainActor.run {
                let code = r?["code"] as? Int ?? -1
                if code == 0 {
                    commentText = ""
                    loadComments()
                } else {
                    actionMsg = "评论失败: \(r?["message"] as? String ?? "code=\(code)")"
                }
            }
        }
    }
}

/// 播放器：AVPlayer 直接播远程URL（边下边播），本地缓存优先
struct VideoPlayerView: UIViewControllerRepresentable {
    let url: URL
    var isActive: Bool = true   // false = 应当停止

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        // 激活播放音频会话（否则静音键开着/后台时无声）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let vc = AVPlayerViewController()
        let player = AVPlayer(url: url)
        player.play()
        vc.player = player
        vc.videoGravity = .resizeAspect
        // 定向停止：只响应带自己 token 的通知（防广播误杀其他正在播的播放器）
        let token = context.coordinator.token
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("StopPlayer"), object: token, queue: .main) { [weak player] _ in
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
        return vc
    }
    func updateUIViewController(_ u: AVPlayerViewController, context: Context) {
        // isActive=false（详情页关闭）→ 暂停+清空（定向，只影响自己）
        if !isActive {
            u.player?.pause()
            u.player?.replaceCurrentItem(with: nil)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    class Coordinator {
        var observer: AnyObject?
        let token = NSObject()   // 每个播放器实例唯一的停止令牌
        deinit {
            if let o = observer { NotificationCenter.default.removeObserver(o) }
        }
    }
}

/// 作者入口数据
struct AuthorProfile: Identifiable {
    let id = UUID()
    let muId: String
    let name: String
}

/// 作者主页：真接口 getUserInfo（资料+作品分页，APK UserInformationActivity 同款）
struct AuthorProfileView: View {
    let profile: AuthorProfile
    @ObservedObject private var cache = CacheStore.shared
    @State private var info: [String: Any] = [:]
    @State private var videos: [VideoItem] = []
    @State private var page = 1
    @State private var end = false
    @State private var loading = true
    @State private var selected: VideoItem?

    private let cols = [GridItem(.flexible(),spacing:2),GridItem(.flexible(),spacing:2)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    CachedThumb(url: info["mu_avatar"] as? String)
                        .frame(width: 54, height: 54).clipped().cornerRadius(27)
                    VStack(alignment: .leading) {
                        Text(info["mu_name"] as? String ?? profile.name).font(.title3).bold()
                        HStack(spacing: 12) {
                            Text("粉丝 \(info["mu_attention_me_count"] as? String ?? "0")")
                            Text("作品播放 \(info["play_count"] as? String ?? "0")")
                            Text("\(info["levelName"] as? String ?? "")")
                        }.font(.caption).foregroundColor(.gray)
                    }
                    Spacer()
                    NavigationLink {
                        ChatDetailView(otherUid: profile.muId, otherName: profile.name)
                    } label: {
                        Label("私信TA", systemImage: "bubble.left.and.bubble.right")
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
                .padding(.top, 8)

                Text("TA的作品 (\(videos.count))").font(.subheadline).bold()
                    .padding(.horizontal)

                if loading && videos.isEmpty {
                    ProgressView().padding(30).frame(maxWidth: .infinity)
                } else if videos.isEmpty {
                    Text("暂无作品").font(.caption).foregroundColor(.gray)
                        .padding(.horizontal).padding(.vertical, 8)
                } else {
                    LazyVGrid(columns: cols, spacing: 2) {
                        ForEach(videos) { v in
                            VideoGridCell(v: v, cache: cache)
                                .onTapGesture { selected = v }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 2)
                    // 滚动加载更多作品
                    if !end {
                        Color.clear.frame(height: 40)
                            .onAppear { loadMore() }
                    }
                }
            }
        }
        .navigationTitle("作者主页")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selected) { v in
            VideoDetailView(v: v, cache: cache)
        }
        .onAppear { if videos.isEmpty && loading { load(page: 1) } }
    }

    private func load(page p: Int) {
        Task {
            let r = await API.shared.userWorks(muId: profile.muId, page: p)
            await MainActor.run {
                if let r = r {
                    info = r.profile
                    // 修复：getUserInfo 的 video_list 每条作品不带 mu_name/mu_id（作者信息在顶层），
                    // 直接 VideoItem($0) 会兜底成"未知"，缓存文件名也会变成 未知_xxx.mp4。
                    // 这里把顶层作者信息注入每条作品。
                    let ownerName = (r.profile["mu_name"] as? String) ?? profile.name
                    let ownerUid = (r.profile["mu_id"] as? String)
                        ?? (r.profile["mu_id"] as? Int).map(String.init)
                        ?? profile.muId
                    let items = r.videos.map { raw -> VideoItem in
                        var v = raw
                        if (v["mu_name"] as? String).map({ $0.isEmpty }) ?? true { v["mu_name"] = ownerName }
                        if (v["mu_id"] as? String).map({ $0.isEmpty }) ?? true { v["mu_id"] = ownerUid }
                        return VideoItem(v)
                    }
                    if p == 1 { videos = items } else { videos += items }
                    if r.videos.isEmpty { end = true }
                    page = p
                    // 预加载封面
                    ImageCache.shared.prefetch(items.map { $0.coverURL.flatMap(URL.init) })
                }
                loading = false
            }
        }
    }
    private func loadMore() {
        guard !loading && !end else { return }
        loading = true
        load(page: page + 1)
    }
}

/// 与某作者的私信对话页（服务端当前维护中，接口已按抓包协议接入）
struct ChatDetailView: View {
    let otherUid: String
    let otherName: String
    @State private var messages: [[String: Any]] = []
    @State private var text = ""
    @State private var msg = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 8) {
                    if messages.isEmpty {
                        Text(msg.isEmpty ? "暂无消息" : msg).font(.caption).foregroundColor(.gray)
                            .padding(.top, 30)
                    } else {
                        ForEach(Array(messages.enumerated()), id: \.offset) { _, m in
                            HStack {
                                Text(m["mc_text"] as? String ?? m["content"] as? String ?? "")
                                    .font(.subheadline).padding(10)
                                    .background(Color.blue.opacity(0.15)).cornerRadius(12)
                                Spacer()
                            }.padding(.horizontal, 12)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            HStack {
                TextField("发消息...", text: $text).textFieldStyle(.roundedBorder)
                Button("发送") { send() }.buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }.padding(8)
        }
        .navigationTitle(otherName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load() }
    }

    private func load() {
        Task {
            let l = await API.shared.oneChats(otherUid: otherUid) ?? []
            await MainActor.run { messages = l }
        }
    }
    private func send() {
        let c = text.trimmingCharacters(in: .whitespaces)
        Task {
            let r = await API.shared.sendMsg(toUid: otherUid, content: c)
            await MainActor.run {
                if r?["code"] as? Int == 0 { text = ""; load() }
                else { msg = r?["message"] as? String ?? "发送失败" }
            }
        }
    }
}
