import SwiftUI
import BaduanjinCore

struct PrivateUploadView: View {
    @EnvironmentObject var model: AppModel
    @State private var token = ""
    @State private var repos: [PrivateDestination] = []
    @State private var selected: Int64 = 0
    @State private var studyID = ""
    @State private var wifiOnly = true
    @State private var acceptedOnly = false
    @State private var confirm = false
    @State private var job: Task<Void,Never>?
    @State private var cancellation: ExportCancellation?
    @State private var message = ""
    @State private var sending = false
    private var destination: PrivateDestination? { repos.first { $0.id == selected } }
    private var subject: Study? { model.studies.first { $0.id == studyID } }
    private var rows: [Trial] {
        model.trials.filter {
            !$0.diagnostic && $0.studyID == studyID &&
            (!acceptedOnly || $0.accepted || ($0.calibration != nil && $0.status == "calibration_complete" && $0.qualityPassed))
        }
    }
    var body: some View {
        Form {
            Section {
                Picker("受试者",selection:$studyID) {
                    Text("请选择").tag("")
                    ForEach(model.studies) { s in Text(s.subject+" · "+String(s.id.prefix(8))).tag(s.id) }
                }
                Toggle("仅合格动作与已完成校正",isOn:$acceptedOnly)
                Text("共 \(rows.count) 条，含 \(rows.filter { $0.calibration != nil }.count) 条校正。默认包括补录和以往尝试，不上传诊断。")
                    .font(.footnote).foregroundStyle(.secondary)
                if !studyID.isEmpty {
                    Text("目录 Baduanjin/"+studyID).font(.caption.monospaced()).textSelection(.enabled)
                }
            } header: { Text("选择记录") }
            .disabled(model.busy || job != nil)
            Section {
                Toggle("仅使用 Wi-Fi",isOn:$wifiOnly)
                SecureField("GitHub 限定权限令牌",text:$token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("githubToken")
                    .onChange(of:token) { _,_ in selected = 0; repos = []; message = "" }
                Button("读取我的私有仓库") { perform(upload:false) }
                    .accessibilityIdentifier("loadPrivateRepos").disabled(token.isEmpty)
                if !repos.isEmpty {
                    Picker("私有仓库",selection:$selected) {
                        Text("请选择").tag(Int64(0))
                        ForEach(repos) { r in Text(r.full_name).tag(r.id) }
                    }
                }
                DisclosureGroup("如何授权") {
                    Text("用数据账号在 GitHub 创建 fine-grained token。只选目标私有仓库，Contents 设为 Read and write。在此粘贴，离开页面后清空。不要将令牌发给他人。")
                    Link("打开 GitHub 令牌设置",destination:URL(string:"https://github.com/settings/personal-access-tokens/new")!)
                }.font(.footnote)
            } header: { Text("连接 GitHub") }
            .disabled(model.busy || job != nil)
            Section {
                if job != nil {
                    HStack { ProgressView(); Text(sending ? model.uploadMessage : "正在读取私有仓库…") }
                    Button("停止",role:.cancel) { stop() }
                } else {
                    Button("确认上传 \(rows.count) 条 TXT 记录") { confirm = true }
                        .disabled(model.busy || rows.isEmpty || destination == nil || subject == nil)
                        .accessibilityIdentifier("confirmTXT")
                }
                if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            } footer: {
                Text("只传维特 27 列 TXT，含采集时间和设备标识。文件按任务编号、动作和尝试分组，较大的文件分段。请保持前台。中断后可重试，一致的文件自动跳过。手机记录始终保留。")
            }
        }
        .navigationTitle("上传 TXT").navigationBarTitleDisplayMode(.inline)
        .onAppear { if studyID.isEmpty { studyID = model.study?.id ?? "" } }
        .onDisappear { stop(); token = ""; repos = []; selected = 0 }
        .confirmationDialog("上传到 GitHub 私有仓库",isPresented:$confirm,titleVisibility:.visible) {
            Button("开始上传") { perform(upload:true) }
            Button("取消",role:.cancel) {}
        } message: {
            Text("受试者 \(subject?.subject ?? "") 的 \(rows.count) 条记录将传至 \(destination?.full_name ?? "") 默认分支。请确认已获授权，且仓库仅限获准人员访问。")
        }
    }

    private func stop() { cancellation?.cancel(); job?.cancel() }
    @MainActor private func perform(upload: Bool) {
        guard job == nil, !model.busy, let sessions = model.files?.sessions else { return }
        let target = destination, id = studyID, records = rows
        if upload && (target == nil || records.isEmpty || subject == nil) { return }
        let client: PrivateTXTClient
        do { client = try PrivateTXTClient(token:token,wifiOnly:wifiOnly) }
        catch { message = error.localizedDescription; return }
        message = ""; sending = upload
        if !upload { repos = []; selected = 0 }
        let cancel = ExportCancellation()
        cancellation = cancel; model.uploading = true; model.uploadMessage = "核对私有仓库…"
        let app = model
        job = Task { @MainActor in
            defer { app.uploading = false; job = nil; cancellation = nil; sending = false }
            do {
                if upload, let target {
                    message = try await client.upload(sessions:sessions,rows:records,studyID:id,to:target,cancel:cancel) { text in
                        Task { @MainActor in if app.uploading { app.uploadMessage = text } }
                    }
                } else {
                    let result = try await client.repositories()
                    try Task.checkCancellation()
                    repos = result
                    if repos.isEmpty { message = "未找到可写的自有私库，请核对账号、目标仓库和权限。" }
                }
            } catch {
                if Task.isCancelled { message = "已停止。已传文件保留，下次重试时会核对。" }
                else if error is URLError { message = "网络不可用或请求超时，请检查网络后重试。" }
                else { message = error.localizedDescription }
            }
        }
    }
}
