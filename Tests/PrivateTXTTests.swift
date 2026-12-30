import XCTest
import Foundation
import CryptoKit
@testable import BaduanjinCore

final class PrivateTXTTests: XCTestCase {
    private func record(_ files: StudyFiles, compact: Bool) throws -> Trial {
        let study = try XCTUnwrap(files.study)
        let a = try Assignment(study:study.id,action:2,slot:1,attempt:compact ? 1 : 2)
        var meta: [String:Any] = ["diagnostic":false,"assignment":try JSONFile.object(a),
            "study_id":study.id,"study":try JSONFile.object(study),"time_zone_offset_seconds":28800,
            "devices":[["address":"sensor-a","name":"WT-test","settings":["114":["words":[6]]]]]]
        if compact { meta["storage"] = VendorTXT.storage }
        let writer = try SessionWriter(root:files.sessions,metadata:meta)
        let a1 = Data([0x55,0x61,0,8]+[UInt8](repeating:0,count:16))
        let mag = Data([0x55,0x71,0x3a,0,150,0]+[UInt8](repeating:0,count:14))
        writer.raw(id:"sensor-a",ns:1,wall:1000,data:mag)
        writer.event(ns:1,message:"local only")
        writer.frame(id:"sensor-a",ns:1,wall:1000,frame:WitFrame(mag),verified:true)
        for i in 2...501 {
            writer.frame(id:"sensor-a",ns:UInt64(i),wall:1000+Int64(i),frame:WitFrame(a1),verified:true)
        }
        let done = expectation(description:"durable")
        writer.close(summary:["quality_passed":true,"normal_completion":true,"status":"complete"]) { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
            done.fulfill()
        }
        wait(for:[done],timeout:15)
        try files.recover()
        let trial = try XCTUnwrap(files.trials.first { $0.id == writer.directory.lastPathComponent })
        XCTAssertTrue(trial.accepted)
        if compact {
            let names = try FileManager.default.contentsOfDirectory(atPath:writer.directory.path)
            XCTAssertEqual(Set(names),Set(["summary.json","metadata.json","recording.txt"]))
            XCTAssertEqual(try files.summary(trial.id)["txt_rows"] as? Int,500)
        }
        return trial
    }
    func testLegacyAndNewProduceIdenticalTXTAndNoOtherExport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let files = try StudyFiles(root:root)
        try files.create(subject:"fixture-only",at:1)
        let rows = try [record(files,compact:true),record(files,compact:false)]
        func export() throws -> [URL] { try TextTransfer.export(root:root,trials:rows,cancel:ExportCancellation()) { _,_ in } }
        let urls = try export()
        XCTAssertEqual(try export(),urls)
        XCTAssertEqual(try ExportFiles.list(root:root).count,2)
        XCTAssertTrue(urls.allSatisfy { $0.pathExtension == "txt" && !$0.path.contains("fixture-only") })
        let first = try Data(contentsOf:urls[0])
        XCTAssertEqual(first,try Data(contentsOf:urls[1]))
        let line = String(decoding:first,as:UTF8.self).components(separatedBy:"\r\n")[1].components(separatedBy:"\t")
        XCTAssertEqual(line.count,27); XCTAssertEqual(line[2],"1.000"); XCTAssertEqual(line[11],"1.000")
        let reader = try FileHandle(forReadingFrom:urls[0]); defer { try? reader.close() }
        var count = 0, reconstructed = VendorTXT.headerBytes
        while let part = try PrivateTXTClient.nextPart(reader,limit:2048) {
            XCTAssertTrue(part.starts(with:VendorTXT.headerBytes)); XCTAssertEqual(part.last,10)
            count += 1; reconstructed.append(part.dropFirst(VendorTXT.headerBytes.count))
        }
        XCTAssertGreaterThan(count,1); XCTAssertEqual(reconstructed,first)
        let saved = files.sessions.appendingPathComponent(rows[0].id).appendingPathComponent(VendorTXT.file)
        var altered = first; altered[VendorTXT.headerBytes.count] = 51; try altered.write(to:saved)
        XCTAssertThrowsError(try export())
        XCTAssertEqual(try Data(contentsOf:urls[0]),first)
        try Data().write(to:saved); try files.recover()
        XCTAssertFalse(try XCTUnwrap(files.trials.first { $0.id == rows[0].id }).accepted)
    }
    private static func repository(id: Int = 1, hidden: Bool = true) throws -> Data {
        try JSONFile.bytes(["id":id,"private":hidden,"visibility":hidden ? "private":"public",
            "full_name":"lab/synthetic","archived":false,"disabled":false,"permissions":["push":true]])
    }
    private static let fake = "github_"+"pat_"+"fixture"
    func testRejectPublicAndReplacedRepository() async throws {
        let d = try JSONDecoder().decode(PrivateDestination.self,from:Self.repository())
        for reply in try [Self.repository(hidden:false),Self.repository(id:2)] {
            let client = try PrivateTXTClient(token:Self.fake,pauseNS:0) { request in
                XCTAssertEqual(request.httpMethod,"GET"); return (reply,200)
            }
            do { try await client.check(d); XCTFail("unsafe destination") } catch {}
        }
        let denied = try JSONDecoder().decode(PrivateDestination.self,from:Self.repository(hidden:false))
        XCTAssertFalse(denied.allowed)
        let diagnostic = Trial(id:"private",assignment:nil,diagnostic:true,quality:true,normal:true,status:"ok")
        XCTAssertThrowsError(try TextTransfer.remotePath(diagnostic))
        XCTAssertThrowsError(try PrivateTXTClient(token:"password",wifiOnly:true))
    }
    func testCreateVerifySkipAndRejectConflictingFile() async throws {
        let d = try JSONDecoder().decode(PrivateDestination.self,from:Self.repository())
        let data = VendorTXT.headerBytes+Data((Array(repeating:"1",count:27).joined(separator:"\t")+"\r\n").utf8)
        let digest = Insecure.SHA1.hash(data:Data("blob \(data.count)\0".utf8)+data).map { String(format:"%02x",$0) }.joined()
        for mode in 0...2 {
            let client = try PrivateTXTClient(token:Self.fake,pauseNS:0) { req in
                XCTAssertEqual(req.url?.host,"api.github.com")
                if req.url?.path == "/repos/lab/synthetic" { return (try Self.repository(),200) }
                XCTAssertTrue(req.url?.path.hasSuffix("/contents/Baduanjin/trial.txt") == true)
                let file: [String:Any] = ["sha":mode == 2 ? "conflict":digest,"size":data.count,"type":"file"]
                if req.httpMethod == "GET" {
                    XCTAssertEqual(req.value(forHTTPHeaderField:"Accept"),"application/vnd.github.object+json")
                    return mode == 0 ? (Data(),404) : (try JSONFile.bytes(file),200)
                }
                XCTAssertEqual(mode,0); XCTAssertEqual(req.httpMethod,"PUT")
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:try XCTUnwrap(req.httpBody)) as? [String:String])
                XCTAssertEqual(body["content"],data.base64EncodedString()); XCTAssertNil(body["sha"])
                return (try JSONFile.bytes(["content":file]),201)
            }
            do {
                let created = try await client.send(data,path:"Baduanjin/trial.txt",to:d)
                XCTAssertNotEqual(mode,2); XCTAssertEqual(created,mode == 0)
            } catch { if mode != 2 { throw error } }
        }
    }
    func testLargeSubjectUploadWithOnlyTXTNoDiskExports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let files = try StudyFiles(root:root)
        let study = UUID().uuidString
        let a = try Assignment(study:study,action:1,slot:1,attempt:2)
        let trial = Trial(id:"fixture",assignment:a,diagnostic:false,quality:true,normal:true,status:"complete")
        let dir = files.sessions.appendingPathComponent(trial.id)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        var data = VendorTXT.headerBytes
        let row = Data((Array(repeating:"1.000",count:27).joined(separator:"\t")+"\r\n").utf8)
        for _ in 0..<30000 { data.append(row) }
        XCTAssertGreaterThan(data.count,4*1024*1024)
        try data.write(to:dir.appendingPathComponent(VendorTXT.file))
        try JSONFile.write(["study_id":study,"storage":VendorTXT.storage],to:dir.appendingPathComponent("metadata.json"))
        try JSONFile.write(["txt_bytes":data.count,"txt_sha256":JSONFile.sha(data)],to:dir.appendingPathComponent("summary.json"))
        let dest = try JSONDecoder().decode(PrivateDestination.self,from:Self.repository())
        let client = try PrivateTXTClient(token:Self.fake,pauseNS:0) { req in
            if req.url?.path == "/repos/lab/synthetic" { return (try Self.repository(),200) }
            XCTAssertTrue(req.url?.path.contains("/contents/Baduanjin/"+study+"/action_02/") == true)
            XCTAssertTrue(req.url?.path.hasSuffix(".txt") == true)
            if req.httpMethod == "GET" { return (Data(),404) }
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with:try XCTUnwrap(req.httpBody)) as? [String:String])
            let part = try XCTUnwrap(Data(base64Encoded:body["content"] ?? ""))
            XCTAssertTrue(part.starts(with:VendorTXT.headerBytes)); XCTAssertEqual(part.last,10)
            let hash = Insecure.SHA1.hash(data:Data("blob \(part.count)\0".utf8)+part).map { String(format:"%02x",$0) }.joined()
            let file: [String:Any] = ["type":"file","size":part.count,"sha":hash]
            return (try JSONFile.bytes(["content":file]),201)
        }
        let result = try await client.upload(sessions:files.sessions,rows:[trial],studyID:study,to:dest,cancel:ExportCancellation()) { _ in }
        XCTAssertTrue(result.contains("新增 2 个 TXT"))
        XCTAssertTrue(try ExportFiles.list(root:root).isEmpty)
        XCTAssertEqual(try Data(contentsOf:dir.appendingPathComponent(VendorTXT.file)),data)
        do {
            _ = try await client.upload(sessions:files.sessions,rows:[trial],studyID:UUID().uuidString,to:dest,cancel:ExportCancellation()) { _ in }
            XCTFail("mixed study")
        } catch {}
    }
}
