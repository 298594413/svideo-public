import Foundation
import CryptoKit
import CommonCrypto

/// 快猫 svideo 协议层
/// - 域名轮换: 4个备用域名，逐个探测可用的
/// - 签名: sig = MD5(按key排序的"&k=v(urlEncode)"拼接串 + "maomi_pass_xyz")
/// - AES: AES/ECB/NoPadding, key=625202f9149maomi (部分场景用)
final class API {
    static let shared = API()

    // Constants（从 smali com.mylibrary.Constant 提取）
    let domains = [
        "api.kkmmapi.com",
        "api.ppmapi.com",
        "888.apikm.com",
        "999.km58888.com",
    ]
    let sigKey = "maomi_pass_xyz"
    let aesPwd = "625202f9149maomi"
    let aesIv  = "5efd3f6060emaomi"

    /// 当前可用域名（探测后缓存 + 持久化到 UserDefaults，避免每次冷启动重复探测）
    private(set) var currentDomain: String? {
        didSet {
            if let d = currentDomain { UserDefaults.standard.set(d, forKey: "svideo_current_domain") }
            else { UserDefaults.standard.removeObject(forKey: "svideo_current_domain") }
        }
    }
    /// 登录 token（持久化到 UserDefaults，重启保持登录）
    var token: String? {
        didSet {
            if let t = token { UserDefaults.standard.set(t, forKey: "mu_token") }
            else { UserDefaults.standard.removeObject(forKey: "mu_token") }
        }
    }
    init() {
        self.token = UserDefaults.standard.string(forKey: "mu_token")
        // 复用上次成功的域名，冷启动不再串行探测死域名
        self.currentDomain = UserDefaults.standard.string(forKey: "svideo_current_domain")
    }

    // MARK: - 签名
    /// 参数签名：TreeMap 排序 → "k=v&k=v"（value 做 urlEncode）→ MD5(sig串 + key)
    func sign(_ params: [String: String]) -> String {
        let sorted = params.sorted { $0.key < $1.key }
        let joined = sorted.map { k, v in
            let enc = v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v
            return "\(k)=\(enc)"
        }.joined(separator: "&")
        let raw = joined + sigKey
        return md5(raw)
    }

    private func md5(_ s: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 域名探测
    /// 候选入口：实测可用的抓包入口排第一，其余备用；并行探测，首个成功即用
    private let domainCandidates: [(String, String)] = [
        ("18.167.17.100:8099", "http"),   // 2026-12-31 实测唯一可用（108ms）
        ("api.cheetah888.com", "https"),
        ("api.hawkeyegogo.com", "https"),
        ("api.kkmmapi.com", "https"),
        ("api.ppmapi.com", "https"),
        ("888.apikm.com", "https"),
        ("999.km58888.com", "https"),
        ("api.mercenary123.com", "https"),
        ("api.disco8080.com", "https"),
    ]

    /// 探测当前可用域名：优先复用持久化缓存，否则并行探测（5s 超时，首个成功立即返回）
    func detectDomain() async -> String? {
        if let d = currentDomain { return d }

        let found = await withTaskGroup(of: String?.self) { group -> String? in
            for (host, scheme) in domainCandidates {
                group.addTask {
                    if await self.testDomain(host, scheme) {
                        return "\(scheme)://\(host)"
                    }
                    return nil
                }
            }
            var winner: String?
            for await result in group {
                if let r = result {
                    winner = r
                    group.cancelAll()
                    break
                }
            }
            return winner
        }
        currentDomain = found
        return found
    }

    /// 探测入口：调 getSiteName，能 AES 解密出域名列表即视为可用；5s 超时防止卡死
    private func testDomain(_ host: String, _ scheme: String) async -> Bool {
        guard let url = URL(string: "\(scheme)://\(host)/api/system/getSiteName") else { return false }
        var all = deviceParams
        all["data"] = aesEncryptHex("{\"type\":\"1\"}")   // 抓包 getSiteName 的 data
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = signedBody(all).data(using: .utf8)
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            // 响应是 AES 密文 HEX，解密后应含域名列表
            if let text = String(data: data, encoding: .utf8),
               let plain = aesDecryptHex(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               plain.contains("api.") { return true }
            return false
        } catch { return false }
    }

    /// 业务请求失败（网络错误/无响应）时调用：清掉缓存域名，下次重新探测
    func invalidateDomain() {
        currentDomain = nil
    }

    // MARK: - 请求体构造
    func signedBody(_ params: [String: String]) -> String {
        var p = params
        p["sig"] = sign(params)
        return p.map { k, v in
            let enc = v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v
            return "\(k)=\(enc)"
        }.joined(separator: "&")
    }

    /// 设备参数（参与签名）—— 从 APK 抓包提取
    var deviceParams: [String: String] {
        [
            "_app_version": "1.0.4",
            "_device_id": deviceId,
            "_device_type": "1801-A01",
            "_device_version": "7.1.1",
            "_sdk_version": "25",
        ]
    }
    var deviceId: String {
        // 固定一个设备ID（真机抓包是 866700032808626）—— 用稳定的字符串避免风控
        if let saved = UserDefaults.standard.string(forKey: "device_id") { return saved }
        let id = "866" + String(format: "%012d", Int.random(in: 0...999_999_999_999))
        UserDefaults.standard.set(id, forKey: "device_id")
        return id
    }

    // MARK: - 通用请求（带设备参数 + 响应解密）
    func call(_ path: String, params: [String: String] = [:]) async -> [String: Any]? {
        guard let base = await detectDomain(),
              let url = URL(string: "\(base)\(path)") else { return nil }
        var all = deviceParams
        all.merge(params) { _, new in new }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let tok = token { req.setValue(tok, forHTTPHeaderField: "Authorization") }
        req.httpBody = signedBody(all).data(using: .utf8)
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            return parseResponse(data)
        } catch {
            self.invalidateDomain()
            return nil
        }
    }

    /// 解析响应：可能是明文 JSON，也可能是 AES 加密的大写HEX
    private func parseResponse(_ data: Data) -> [String: Any]? {
        guard let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // 先看是否 JSON
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return obj }
        // 否则当 AES-HEX 解密
        if let plain = aesDecryptHex(text),
           let pdata = plain.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: pdata) as? [String: Any] { return obj }
        return nil
    }

    /// AES-CBC 解密 → 明文字符串（去PKCS7 padding）
    func aesDecryptHex(_ hex: String) -> String? {
        guard let ct = hexToBytes(hex), ct.count % 16 == 0 else { return nil }
        let key = Array(padded16(aesPwd))
        let iv  = Array(padded16(aesIv))
        var out = [UInt8]()
        var prev = iv
        var block = [UInt8](repeating: 0, count: 16)
        for i in stride(from: 0, to: ct.count, by: 16) {
            for j in 0..<16 { block[j] = ct[i+j] }
            let dec = aesDecryptBlock(block, key: key)
            for j in 0..<16 { out.append(dec[j] ^ prev[j]) }
            prev = block
        }
        guard let pad = out.last, pad > 0, pad <= 16 else { return nil }
        return String(bytes: out.dropLast(Int(pad)), encoding: .utf8)
    }

    private func hexToBytes(_ hex: String) -> [UInt8]? {
        var out = [UInt8]()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        return out
    }

    // MARK: - AES-CBC（CommonCrypto，替代手写实现）
    /// 对应 AesEncryptionUtil: AES/CBC/PKCS7Padding(key/iv UTF8补齐16字节) → 大写HEX
    private func aesCBC(_ data: [UInt8], encrypt: Bool) -> [UInt8] {
        let key = Array(padded16(aesPwd))
        let iv  = Array(padded16(aesIv))
        let outCap = data.count + kCCBlockSizeAES128
        var out = [UInt8](repeating: 0, count: outCap)
        var outLen = 0
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        encrypt ? kCCEncrypt : kCCDecrypt,
                        kCCAlgorithmAES,
                        kCCOptionPKCS7Padding,
                        keyPtr.baseAddress, kCCKeySizeAES128,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress, data.count,
                        &out, outCap, &outLen
                    )
                }
            }
        }
        return status == kCCSuccess ? Array(out.prefix(outLen)) : []
    }

    func aesEncryptHex(_ json: String) -> String {
        let ct = aesCBC(Array(json.utf8), encrypt: true)
        return ct.map { String(format: "%02X", $0) }.joined()
    }

    private func padded16(_ s: String) -> [UInt8] {
        var b = Array(s.utf8)
        if b.count < 16 { b += Array(repeating: 0, count: 16 - b.count) }
        return Array(b.prefix(16))
    }

    // MARK: - 业务接口
    /// 登录：JSON{email,password} → AES加密成大写HEX → POST form "data=<hex>" + sig
    func login(phone: String, password: String) async -> [String: Any]? {
        let json = "{\"email\":\"\(phone)\",\"password\":\"\(password)\"}"
        let enc = aesEncryptHex(json)
        let r = await call("/api/users/login", params: ["data": enc])
        // token 字段：抓包确认是 mu_token；同时保存 mu_id（评论/收藏用）
        if let d = r?["data"] as? [String: Any] {
            for k in ["mu_token", "token", "accessToken", "uToken", "sessionId"] {
                if let t = d[k] as? String { token = t; break }
            }
            // mu_id 兼容 String/Int（评论/收藏的鉴权全靠 data 里的 uId）
            if let uid = d["mu_id"] as? String {
                UserDefaults.standard.set(uid, forKey: "mu_id")
            } else if let uid = d["mu_id"] as? Int {
                UserDefaults.standard.set(String(uid), forKey: "mu_id")
            }
        }
        return r
    }

    // MARK: - 社区接口（参数名实测探明：mvId/uId）
    func comments(mvId: String, page: Int = 1) async -> [[String: Any]]? {
        let enc = aesEncryptHex("{\"mvId\":\"\(mvId)\",\"page\":\(page),\"perPage\":20}")
        let r = await call("/api/community/listComments", params: ["data": enc])
        guard let data = r?["data"] else { return nil }
        if let arr = data as? [[String: Any]] { return arr }
        if let dict = data as? [String: Any], let list = dict["list"] as? [[String: Any]] { return list }
        return nil
    }

    func addComment(mvId: String, content: String) async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        // 抓包确认字段名 mcText
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"mvId\":\"\(mvId)\",\"mcText\":\"\(content)\"}")
        return await call("/api/community/addComment", params: ["data": enc])
    }

    func likeVideo(mvId: String) async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"mvId\":\"\(mvId)\"}")
        return await call("/api/community/videoLike", params: ["data": enc])
    }

    func collectVideo(mvId: String) async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"mvId\":\"\(mvId)\"}")
        return await call("/api/community/videoCollect", params: ["data": enc])
    }

    func collectList(page: Int = 1) async -> [[String: Any]]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"page\":\(page),\"perPage\":14}")
        let r = await call("/api/community/videoCollectList", params: ["data": enc])
        guard let data = r?["data"] else { return nil }
        var list: [[String: Any]] = []
        if let arr = data as? [[String: Any]] { list = arr }
        else if let dict = data as? [String: Any], let l = dict["list"] as? [[String: Any]] { list = l }
        // 收藏列表结构：{vc_id, mv_id, video:{mv_title,mv_img_url,mv_editor...}}
        // 平铺 video 子对象，让 VideoItem 直接读
        return list.map { item -> [String: Any] in
            var v = item
            if let video = item["video"] as? [String: Any] {
                for (k, val) in video { v[k] = val }
            }
            return v
        }
    }

    /// 关注列表（实测需 uId，累积式分页：page=N 返回前 N*20 条）
    func attentionListUsers(page: Int = 1) async -> [[String: Any]]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"page\":\(page),\"perPage\":20}")
        let r = await call("/api/community/attentionList", params: ["data": enc])
        guard let data = r?["data"] else { return nil }
        if let arr = data as? [[String: Any]] { return arr }
        if let dict = data as? [String: Any], let list = dict["list"] as? [[String: Any]] { return list }
        return nil
    }

    /// 作者主页（getUserInfo 带分页：资料 + video_list 作品列表，APK UserInformationActivity 同款）
    func userWorks(muId: String, page: Int = 1) async -> (profile: [String: Any], videos: [[String: Any]])? {
        let me = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(muId)\",\"meId\":\"\(me)\",\"page\":\(page),\"perPage\":10}")
        let r = await call("/api/users/getUserInfo", params: ["data": enc])
        guard let data = r?["data"] as? [String: Any] else { return nil }
        var vids: [[String: Any]] = []
        if let vl = data["video_list"] as? [[String: Any]] { vids = vl }
        return (data, vids)
    }

    /// 关注用户（实测参数 attentionId + uId，带token）
    func followUser(attentionId: String) async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"attentionId\":\"\(attentionId)\",\"uId\":\"\(uid)\"}")
        return await call("/api/community/attentionUser", params: ["data": enc])
    }

    /// 与某用户的私信记录
    func oneChats(otherUid: String) async -> [[String: Any]]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"otherUid\":\"\(otherUid)\"}")
        let r = await call("/api/chats/listOneChats", params: ["data": enc])
        guard let data = r?["data"] else { return nil }
        if let dict = data as? [String: Any], let list = dict["list"] as? [[String: Any]] { return list }
        if let arr = data as? [[String: Any]] { return arr }
        return nil
    }

    /// 发私信
    func sendMsg(toUid: String, content: String) async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"toUid\":\"\(toUid)\",\"content\":\"\(content)\"}")
        return await call("/api/chats/sendMsg", params: ["data": enc])
    }

    /// 私信用户列表
    func chatUsers() async -> [[String: Any]]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\"}")
        let r = await call("/api/chats/getChatUsers", params: ["data": enc])
        guard let data = r?["data"] else { return nil }
        if let dict = data as? [String: Any], let list = dict["list"] as? [[String: Any]] { return list }
        if let arr = data as? [[String: Any]] { return arr }
        return nil
    }

    /// 用户信息（登录后显示资料）—— 抓包确认用 userdata + uId
    func userInfo() async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\"}")
        let r = await call("/api/users/userdata", params: ["data": enc])
        return r?["data"] as? [String: Any]
    }

    // MARK: - 视频列表（热门/广场）
    // 抓包确认：data={"page":N,"perPage":14,"uId":登录ID}
    // 热门=listHot（最新1-2天），广场=listAll（可翻页看历史）
    private func videoListRequest(_ path: String, page: Int, perPage: Int = 14) async -> [[String: Any]]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"page\":\(page),\"perPage\":\(perPage),\"uId\":\"\(uid)\"}")
        let r = await call(path, params: ["data": enc])
        guard let data = r?["data"] else { return nil }
        if let arr = data as? [[String: Any]] { return arr }
        if let dict = data as? [String: Any], let list = dict["list"] as? [[String: Any]] { return list }
        return nil
    }

    /// 热门（最新内容）
    func videoList(page: Int = 1) async -> [[String: Any]]? {
        return await videoListRequest("/api/videos/listHot", page: page)
    }

    /// 广场（可翻页历史）
    func squareList(page: Int = 1) async -> [[String: Any]]? {
        return await videoListRequest("/api/videos/listAll", page: page)
    }

    /// 视频详情：服务端直接返回替换好CDN域名的播放地址 + 收藏/关注状态
    func videoDetail(mvId: String) async -> [String: Any]? {
        let uid = UserDefaults.standard.string(forKey: "mu_id") ?? ""
        let enc = aesEncryptHex("{\"uId\":\"\(uid)\",\"mvId\":\"\(mvId)\",\"type\":\"2\"}")
        let r = await call("/api/videos/detail", params: ["data": enc])
        return r?["data"] as? [String: Any]
    }
}
