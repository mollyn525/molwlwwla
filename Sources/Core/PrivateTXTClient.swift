import Foundation
import CryptoKit

public struct PrivateDestination: Decodable, Identifiable, Sendable {
    public let id: Int64
    public let full_name: String
    let visibility: String?
    let archived: Bool?
    let disabled: Bool?
    let permissions: Permissions?
    let isPrivate: Bool
    struct Permissions: Decodable, Sendable { let push: Bool? }
    enum CodingKeys: String, CodingKey {
        case id,full_name,visibility,archived,disabled,permissions
        case isPrivate = "private"
    }
    var allowed: Bool {
        isPrivate && visibility == "private" && archived == false && disabled != true && permissions?.push == true &&
        full_name.range(of:"^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$",options:.regularExpression) != nil &&
        ![".",".."].contains(String(full_name.split(separator:"/").last ?? ""))
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?)->Void) {
        completionHandler(nil)
    }
}

/// One transient session per explicit user action. The token is never persisted, logged or passed to the build workflow.
public final class PrivateTXTClient: Sendable {
    typealias Request = @Sendable (URLRequest) async throws -> (Data,Int)
    private let token: String
    private let request: Request
    private let pauseNS: UInt64
    public convenience init(token: String, wifiOnly: Bool) throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.allowsCellularAccess = !wifiOnly; config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration:config)
        try self.init(token:token,pauseNS:1_100_000_000) { req in
            let (bytes,response) = try await session.data(for:req,delegate:NoRedirect())
            guard let http = response as? HTTPURLResponse else { throw LabError.invalid("GitHub 响应无效") }
            return (bytes,http.statusCode)
        }
    }
    init(token: String, pauseNS: UInt64, request: @escaping Request) throws {
        let clean = token.trimmingCharacters(in:.whitespacesAndNewlines)
        guard clean.hasPrefix("github_pat_"), clean.utf8.count < 512,
              clean.range(of:"^[A-Za-z0-9_]+$",options:.regularExpression) != nil else {
            throw LabError.invalid("请输入仅授权目标私库的 fine-grained token，不能使用密码或传统令牌")
        }
        self.token = clean; self.request = request; self.pauseNS = pauseNS
    }
    private func call(_ path: String, put: Data? = nil, missingOK: Bool = false) async throws -> Data? {
        try Task.checkCancellation()
        guard let url = URL(string:"https://api.github.com/"+path), url.host == "api.github.com" else {
            throw LabError.invalid("GitHub 地址错误")
        }
        var req = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData)
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("Baduanjin-iOS",forHTTPHeaderField:"User-Agent")
        // GET metadata for existing parts above 1 MiB requires GitHub's object media type.
        req.setValue(missingOK ? "application/vnd.github.object+json" : "application/vnd.github+json",forHTTPHeaderField:"Accept")
        req.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        if let put {
            req.httpMethod = "PUT"
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
            req.httpBody = try JSONFile.bytes(["message":"Add recording TXT [skip ci]","content":put.base64EncodedString()])
        }
        let (data,status) = try await request(req)
        switch status {
        case 200 where put == nil, 201 where put != nil: return data
        case 404 where missingOK: return nil
        case 401: throw LabError.invalid("授权已失效，请重新输入私库令牌")
        case 403,429: throw LabError.invalid("GitHub 拒绝写入或限速，检查 Contents 权限并稍后重试")
        case 409,422: throw LabError.invalid("文件冲突、分支受保护或仓库未就绪，未覆盖远端记录")
        default: throw LabError.invalid("GitHub 请求失败（HTTP \(status)），请核对仓库和授权")
        }
    }
    public func repositories() async throws -> [PrivateDestination] {
        var result: [PrivateDestination] = []
        for page in 1...10 {
            let path = "user/repos?visibility=private&affiliation=owner&per_page=100&page=\(page)"
            let data = try await call(path) ?? Data()
            let list = try JSONDecoder().decode([PrivateDestination].self,from:data)
            result += list.filter(\.allowed)
            if list.count < 100 { break }
        }
        return result.sorted { $0.full_name < $1.full_name }
    }
    func check(_ dest: PrivateDestination) async throws {
        guard dest.allowed else { throw LabError.invalid("只能上传到有写权限的私有仓库") }
        let data = try await call("repos/"+dest.full_name) ?? Data()
        let current = try JSONDecoder().decode(PrivateDestination.self,from:data)
        guard current.allowed, current.id == dest.id, current.full_name == dest.full_name else {
            throw LabError.invalid("仓库已变更或不再私有，已停止上传")
        }
    }
    private struct RemoteFile: Decodable {
        let sha: String
        let size: Int
        let type: String
    }
    private struct Created: Decodable { let content: RemoteFile }
    // GitHub returns the standard Git blob object ID. Compare before skipping a retry and after creation.
    static func matches(_ data: Data, sha: String) -> Bool {
        var hash = Insecure.SHA1()
        hash.update(data:Data("blob \(data.count)\0".utf8)); hash.update(data:data)
        return hash.finalize().map { String(format:"%02x",$0) }.joined() == sha
    }
    func send(_ data: Data, path: String, to dest: PrivateDestination) async throws -> Bool {
        guard data.starts(with:VendorTXT.headerBytes), data.count > VendorTXT.headerBytes.count,
              path.hasPrefix("Baduanjin/"), path.hasSuffix(".txt"), !path.contains(".."),
              path.range(of:"^[A-Za-z0-9_./-]+$",options:.regularExpression) != nil else {
            throw LabError.invalid("只允许提交维特 TXT")
        }
        try await check(dest)
        let api = "repos/"+dest.full_name+"/contents/"+path
        let remote: RemoteFile, created: Bool
        if let existing = try await call(api,missingOK:true) {
            remote = try JSONDecoder().decode(RemoteFile.self,from:existing); created = false
        } else {
            try await check(dest)
            let result = try await call(api,put:data) ?? Data()
            remote = try JSONDecoder().decode(Created.self,from:result).content; created = true
        }
        guard remote.type == "file", remote.size == data.count, Self.matches(data,sha:remote.sha) else {
            throw LabError.invalid("同名文件内容不同或上传校验失败，已停止，未覆盖旧文件")
        }
        if created && pauseNS > 0 { try await Task.sleep(nanoseconds:pauseNS) }
        return created
    }

    /// Split on row boundaries. Each piece is a standalone 27-column TXT, with its own header.
    static func nextPart(_ file: FileHandle, limit: Int = 4*1024*1024) throws -> Data? {
        let start = try file.offset()
        guard var data = try file.read(upToCount:limit), !data.isEmpty else { return nil }
        guard let end = data.lastIndex(of:10) else { throw LabError.invalid("TXT 分段失败") }
        if end != data.index(before:data.endIndex) {
            data = Data(data[...end]); try file.seek(toOffset:start+UInt64(data.count))
        }
        if start > 0 { data.insert(contentsOf:VendorTXT.headerBytes,at:0) }
        return data
    }

    public func upload(sessions: URL, rows: [Trial], studyID: String, to dest: PrivateDestination,
                       cancel: ExportCancellation, progress: @Sendable (String)->Void) async throws -> String {
        guard !rows.isEmpty, rows.allSatisfy({ !$0.diagnostic && $0.studyID == studyID }) else {
            throw LabError.invalid("请选择一名受试者的记录")
        }
        try await check(dest)
        let fm = FileManager.default
        var created = 0, skipped = 0, incomplete = 0
        for (index,trial) in rows.enumerated() {
            try cancel.check(); try Task.checkCancellation()
            let progressText = "\(index+1)/\(rows.count) · "+TextTransfer.label(trial)
            progress(progressText)
            let path = try TextTransfer.remotePath(trial)
            let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:work,withIntermediateDirectories:false)
            defer { try? fm.removeItem(at:work) }
            let source: URL
            do {
                source = try autoreleasepool {
                    try TextTransfer.source(sessions:sessions,trial:trial,work:work,cancel:cancel).0
                }
            } catch {
                try cancel.check(); try Task.checkCancellation()
                if !trial.qualityPassed { incomplete += 1; continue }
                throw LabError.invalid("第 \(index+1) 条准备失败。"+error.localizedDescription)
            }
            let reader = try FileHandle(forReadingFrom:source)
            defer { try? reader.close() }
            var seq = 0
            while let data = try Self.nextPart(reader) {
                try cancel.check(); try Task.checkCancellation()
                seq += 1
                let suffix = String(format:"_part_%03d.txt",seq)
                let name = seq == 1 ? path : String(path.dropLast(4))+suffix
                if try await send(data,path:name,to:dest) { created += 1 } else { skipped += 1 }
                progress(progressText+" · 已核对 \(created+skipped) 个 TXT")
            }
        }
        let result = "新增 \(created) 个 TXT，已有且一致 \(skipped) 个。"
        return incomplete == 0 ? result : result+"另有 \(incomplete) 条未通过质量检查且无法生成完整 TXT，未上传，请检查本地记录。"
    }
}
