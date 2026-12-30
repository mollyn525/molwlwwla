import Foundation
import CryptoKit

extension VendorTXT {
    public static let storage = "wit_txt27_v1"
    public static let file = "recording.txt"
}

/// Each formal attempt and calibration has its own immutable path. No subject name is uploaded.
public enum TextTransfer {
    static func validate(_ trial: Trial) throws {
        guard trial.id.range(of:"^[A-Za-z0-9-]{1,100}$",options:.regularExpression) != nil,
              trial.studyID.map({ UUID(uuidString:$0) != nil }) ?? trial.diagnostic else {
            throw LabError.invalid("记录或任务编号无效")
        }
    }
    static func label(_ trial: Trial) -> String {
        if let a = trial.assignment {
            return String(format:"action_%02d_slot_%03d_attempt_%03d",a.action+1,a.record_number,a.slot_attempt)
        }
        return trial.calibration?.kind.rawValue ?? "diagnostic"
    }
    static func remotePath(_ trial: Trial) throws -> String {
        try validate(trial)
        guard !trial.diagnostic, let study = trial.studyID else { throw LabError.invalid("不上传诊断记录") }
        let kind = trial.assignment.map { String(format:"action_%02d",$0.action+1) } ?? "calibration"
        return "Baduanjin/"+study+"/"+kind+"/"+label(trial)+"_"+trial.id+".txt"
    }
    private static func ordinary(_ url: URL, directory: Bool = false) throws {
        let values = try url.resourceValues(forKeys:[.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey])
        guard values.isSymbolicLink != true, (directory ? values.isDirectory : values.isRegularFile) == true else {
            throw LabError.invalid("记录路径不安全")
        }
    }
    static func checkText(_ url: URL, cancel: ExportCancellation) throws -> (String,Int) {
        try ordinary(url)
        let file = try FileHandle(forReadingFrom:url); defer { try? file.close() }
        var hash = SHA256(), size = 0, pending = Data(), lines = 0
        while let chunk = try file.read(upToCount:128*1024), !chunk.isEmpty {
            try cancel.check()
            hash.update(data:chunk); size += chunk.count
            pending.append(chunk)
            var start = pending.startIndex
            while let last = pending[start...].firstIndex(of:10) {
                let row = pending[start...last]
                if lines == 0 {
                    guard row.elementsEqual(VendorTXT.headerBytes) else { throw LabError.invalid("维特 TXT 表头不匹配") }
                } else {
                    guard row.count >= 28, row.count < 65536, row.dropLast().last == 13,
                          row.reduce(0,{ $0 + ($1 == 9 ? 1 : 0) }) == 26 else { throw LabError.invalid("维特 TXT 行损坏") }
                }
                start = pending.index(after:last); lines += 1
            }
            pending.removeSubrange(..<start)
            guard pending.count < 65536 else { throw LabError.invalid("TXT 行过长") }
        }
        guard pending.isEmpty, lines > 1 else { throw LabError.invalid("记录没有完整的有效惯性数据") }
        return (hash.finalize().map { String(format:"%02x",$0) }.joined(),size)
    }
    // Legacy conversion uses one temporary TXT at a time. Live TXT is read in place.
    static func source(sessions: URL, trial: Trial, work: URL, cancel: ExportCancellation) throws -> (URL,String) {
        try cancel.check(); try validate(trial)
        let dir = sessions.appendingPathComponent(trial.id,isDirectory:true)
        try ordinary(sessions,directory:true); try ordinary(dir,directory:true)
        let metaURL = dir.appendingPathComponent("metadata.json"), endURL = dir.appendingPathComponent("summary.json")
        try ordinary(metaURL); try ordinary(endURL)
        let meta = try JSONFile.read(metaURL), summary = try JSONFile.read(endURL)
        if let id = trial.studyID {
            guard try StudyTrash.owner(meta) == id else { throw LabError.invalid("受试者归属不匹配") }
        }
        if meta["storage"] as? String == VendorTXT.storage {
            let url = dir.appendingPathComponent(VendorTXT.file)
            let (digest,size) = try checkText(url,cancel:cancel)
            guard summary["txt_sha256"] as? String == digest, summary["txt_bytes"] as? Int == size else {
                throw LabError.invalid("TXT 未完成或校验失败，已保留本地记录")
            }
            return (url,digest)
        }
        try ordinary(dir.appendingPathComponent("samples.csv"))
        let text = work.appendingPathComponent("converted.txt")
        _ = try VendorTXT.write(session:dir,text:text,sources:nil,cancel:cancel)
        let (digest,_) = try checkText(text,cancel:cancel)
        return (text,digest)
    }
    public static func export(root: URL, trials: [Trial], cancel: ExportCancellation, progress:(Int,Int)->Void) throws -> [URL] {
        let fm = FileManager.default, dest = root.appendingPathComponent("exports",isDirectory:true)
        try ordinary(dest,directory:true)
        guard !trials.isEmpty else { throw LabError.invalid("没有可导出的记录") }
        var result = [URL]()
        for trial in trials {
            try autoreleasepool {
                let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
                try fm.createDirectory(at:work,withIntermediateDirectories:false)
                defer { try? fm.removeItem(at:work) }
                let (source,digest) = try Self.source(sessions:root.appendingPathComponent("sessions"),trial:trial,work:work,cancel:cancel)
                let name = (trial.studyID ?? "local")+"_"+label(trial)+"_"+trial.id+".txt"
                let url = dest.appendingPathComponent(name)
                if fm.fileExists(atPath:url.path) {
                    let (previous,_) = try checkText(url,cancel:cancel)
                    guard previous == digest else { throw LabError.invalid("同名 TXT 内容不同，未覆盖") }
                } else {
                    let staged = work.appendingPathComponent("export.txt")
                    try fm.copyItem(at:source,to:staged)
                    guard try checkText(staged,cancel:cancel).0 == digest else { throw LabError.invalid("导出校验失败") }
                    try cancel.check(); try fm.moveItem(at:staged,to:url)
                }
                result.append(url); progress(result.count,trials.count)
            }
        }
        return result
    }
}
