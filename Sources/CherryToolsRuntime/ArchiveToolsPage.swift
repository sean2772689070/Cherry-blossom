import SwiftUI
import Observation
import AppKit
import CherryToolsCore
import MiniCareUI

struct ArchiveJob: Identifiable {
    let id: UUID
    let title: String
    let output: URL
    let compression: Bool
    var state: String
    var started: Date?
    var elapsed: TimeInterval = 0
    var progress = ArchiveProgressSnapshot()
    var finished = false
}
@MainActor public enum ArchiveCommands {
    public static let extensions: Set<String> = ["zip", "7z", "tar", "gz", "bz2", "xz", "tgz", "tbz", "tbz2", "txz", "rar", "cab", "iso", "cpio", "xar", "lz", "lzma", "zst", "001"]
    static func unique(in directory: URL, name: String, suffix: String = "") -> URL {
        let active = Set(ArchiveJobs.shared.jobs.filter { !$0.finished }.map { $0.output.path })
        for index in 0..<10000 {
            let stem = name + (index == 0 ? "" : " \(index + 1)")
            let candidate = directory.appendingPathComponent(stem + suffix)
            if !FileManager.default.fileExists(atPath:candidate.path), !FileManager.default.fileExists(atPath:candidate.path + ".001"), !active.contains(candidate.path), !active.contains(candidate.path + ".001") { return candidate }
        }
        return directory.appendingPathComponent(name + "-" + UUID().uuidString + suffix)
    }
    static func open(_ input: URL) { extract(input, password:nil) }
    static func openMany(_ inputs: [URL]) {
        var seen: Set<String> = []
        for input in inputs.prefix(200) { let first=firstVolume(input); if seen.insert(first.standardizedFileURL.path).inserted { open(first) } }
    }
    static func firstVolume(_ input: URL) -> URL {
        let name = input.lastPathComponent
        if input.pathExtension.range(of:#"^\d{3}$"#,options:.regularExpression) != nil { return input.deletingPathExtension().appendingPathExtension("001") }
        if let range = name.range(of:#"(?i)\.part\d+\.rar$"#,options:.regularExpression) {
            let tail=String(name[range]);let digits=tail.filter(\.isNumber);let first=String(repeating:"0",count:max(0,digits.count-1))+"1"
            return input.deletingLastPathComponent().appendingPathComponent(String(name[..<range.lowerBound])+".part"+first+".rar")
        }
        if input.pathExtension.range(of:#"(?i)^r\d{2}$"#,options:.regularExpression) != nil { return input.deletingPathExtension().appendingPathExtension("rar") }
        return input
    }
    static func compress(_ inputs: [URL], format: String = "zip", password: String? = nil, aes: Bool = false, excludeMacMetadata: Bool = true, volumeMB: Int = 0) {
        guard let first = inputs.first else { return }
        let output = unique(in:first.deletingLastPathComponent(),name:inputs.count == 1 ? first.lastPathComponent : "归档",suffix:"." + format)
        let displayed = volumeMB > 0 ? URL(fileURLWithPath:output.path + ".001") : output
        ArchiveJobs.shared.enqueue(title:"压缩 \(inputs.count) 项 → \(displayed.lastPathComponent)",output:displayed,compression:true) {
            if format == "7z" || volumeMB > 0 { _ = try SevenZipCodec.compress(inputs,output:output,format:format,password:password,volumeMB:volumeMB,aes:aes,excludeMacMetadata:excludeMacMetadata) }
            else { try ArchiveTools.compress(inputs,output:output,format:format,password:password,aes:aes,excludeMacMetadata:excludeMacMetadata) }
        }
    }
    static func extract(_ rawInput: URL, password: String?) {
        let input = firstVolume(rawInput)
        var name = input.deletingPathExtension().lastPathComponent
        if input.pathExtension == "001" { name = URL(fileURLWithPath:name).deletingPathExtension().lastPathComponent }
        if ["gz", "xz", "bz2"].contains(input.pathExtension.lowercased()), name.hasSuffix(".tar") { name = String(name.dropLast(4)) }
        let output = unique(in:input.deletingLastPathComponent(),name:name)
        ArchiveJobs.shared.enqueue(title:"解压 \(input.lastPathComponent)",output:output,compression:false,onPassword:{ requestPassword(input) }) {
            let ext = input.pathExtension.lowercased()
            let standalone = ["gz","bz2","xz"].contains(ext) && !input.deletingPathExtension().lastPathComponent.lowercased().hasSuffix(".tar")
            if standalone || ["7z", "rar", "001", "lzma", "lz", "zst", "cab", "iso"].contains(ext) { try SevenZipCodec.extract(input,destination:output,password:password) }
            else {
                do { try ArchiveTools.extract(input,destination:output,password:password) }
                catch { if error.localizedDescription.localizedCaseInsensitiveContains("passphrase") || error.localizedDescription.localizedCaseInsensitiveContains("password") { throw ArchivePasswordRequired() }; throw error }
            }
        }
    }
    static func requestPassword(_ input: URL) {
        NSApp.activate(ignoringOtherApps:true)
        let field = NSSecureTextField(frame:NSRect(x:0,y:0,width:320,height:24)); field.placeholderString = "归档密码"
        let alert = NSAlert(); alert.messageText = "输入归档密码"; alert.informativeText = input.lastPathComponent; alert.accessoryView = field
        alert.addButton(withTitle:"解压"); alert.addButton(withTitle:"取消")
        if alert.runModal() == .alertFirstButtonReturn { let password = field.stringValue; field.stringValue = ""; extract(input,password:password) }
    }
    static func options(_ inputs: [URL]) {
        NSApp.activate(ignoringOtherApps:true)
        let format = NSPopUpButton(frame:NSRect(x:0,y:100,width:320,height:26)); format.addItems(withTitles:["ZIP", "7z"])
        let password = NSSecureTextField(frame:NSRect(x:0,y:55,width:320,height:24)); password.placeholderString = "密码（可选）"
        let volume = NSTextField(frame:NSRect(x:0,y:10,width:320,height:24)); volume.placeholderString = "每卷大小 MB（留空则不分卷）"
        let view = NSView(frame:NSRect(x:0,y:0,width:320,height:140)); [format,password,volume].forEach { view.addSubview($0) }
        let alert = NSAlert(); alert.messageText = "压缩选项"; alert.informativeText = "输出到当前目录，重名自动编号。7z 加密同时隐藏文件名。"; alert.accessoryView = view
        alert.addButton(withTitle:"开始压缩"); alert.addButton(withTitle:"取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let mb = volume.stringValue.isEmpty ? 0 : Int(volume.stringValue) ?? -1
        guard mb == 0 || (1...100000).contains(mb) else { let error=NSAlert();error.messageText="分卷大小必须是 1–100000 MB。";error.runModal();return }
        compress(inputs,format:format.indexOfSelectedItem == 0 ? "zip" : "7z",password:password.stringValue.isEmpty ? nil : password.stringValue,aes:true,volumeMB:mb)
        password.stringValue = ""
    }
}
@MainActor @Observable final class ArchiveJobs {
    static let shared = ArchiveJobs()
    var jobs: [ArchiveJob] = []
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pending: [(UUID, @Sendable () throws -> Void)] = []
    @ObservationIgnored private var passwordHandlers: [UUID: () -> Void] = [:]
    @ObservationIgnored private var activeCompress = 0
    @ObservationIgnored private var activeExtract = 0
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var progress: [UUID: ArchiveProgress] = [:]
    func enqueue(title: String, output: URL, compression: Bool, onPassword: (() -> Void)? = nil, work: @escaping @Sendable () throws -> Void) {
        guard pending.count < 100 else {
            let alert = NSAlert(); alert.messageText = "归档队列已满"; alert.informativeText = "最多保留 100 个等待任务，请先完成或取消部分任务。"; alert.runModal(); return
        }
        let id = UUID(); jobs.insert(ArchiveJob(id: id, title: title, output: output, compression: compression, state: "排队中"), at: 0)
        pruneHistory()
        passwordHandlers[id] = onPassword
        pending.append((id, work)); pump()
    }
    private func pump() {
        guard activeCompress + activeExtract < 2 else { return }
        guard let index = pending.firstIndex(where: { id, _ in jobs.first(where: { $0.id == id })?.compression == true ? activeCompress < 1 : activeExtract < 1 }) else { return }
        let (id, work) = pending.remove(at: index)
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        if job.compression { activeCompress += 1 } else { activeExtract += 1 }
        update(id, "处理中…", finished: false)
        if let index = jobs.firstIndex(where: { $0.id == id }) { jobs[index].started = Date() }
        let meter = ArchiveProgress(); progress[id] = meter
        startProgressUpdates()
        tasks[id] = Task {
            let worker = Task.detached(priority: .utility) { try ArchiveActivity.$progress.withValue(meter) { try work() } }
            do {
                try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                update(id, "完成", finished: true)
                NSWorkspace.shared.activateFileViewerSelecting([job.output])
            } catch is ArchivePasswordRequired { update(id, "需要密码", finished: true); passwordHandlers[id]?() }
            catch is CancellationError { update(id, "已取消，临时输出已清理", finished: true) }
            catch { update(id, error.localizedDescription, finished: true); NSApp.activate(ignoringOtherApps:true); let alert=NSAlert();alert.messageText="归档未完成";alert.informativeText=error.localizedDescription;alert.runModal() }
            if job.compression { activeCompress -= 1 } else { activeExtract -= 1 }
            tasks[id] = nil; passwordHandlers[id] = nil; progress[id] = nil; pruneHistory(); pump()
        }
        pump()
    }
    private func startProgressUpdates() {
        guard progressTask == nil else { return }
        progressTask = Task {
            while !Task.isCancelled && !progress.isEmpty {
                for (id, meter) in progress {
                    if let index = jobs.firstIndex(where: { $0.id == id }), !jobs[index].finished {
                        jobs[index].progress = meter.snapshot()
                        jobs[index].elapsed = jobs[index].started.map { Date().timeIntervalSince($0) } ?? 0
                    }
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
            }
            progressTask = nil
        }
    }
    func cancel(_ id: UUID) {
        if let index = pending.firstIndex(where: { $0.0 == id }) { pending.remove(at: index); passwordHandlers[id] = nil; update(id, "已取消", finished: true); pruneHistory() }
        else { tasks[id]?.cancel() }
    }
    private func pruneHistory() {
        var completed = 0
        jobs.removeAll { job in
            guard job.finished else { return false }
            completed += 1
            return completed > 40
        }
    }
    private func update(_ id: UUID, _ value: String, finished: Bool) { if let index = jobs.firstIndex(where: { $0.id == id }) { jobs[index].state = value; jobs[index].finished = finished; jobs[index].elapsed = jobs[index].started.map { Date().timeIntervalSince($0) } ?? 0; if let meter = progress[id] { jobs[index].progress = meter.snapshot() } } }
    func cancelAll() async {
        for (id, _) in pending { update(id, "已取消", finished: true) }
        pending = []
        let active = Array(tasks.values)
        for task in active { task.cancel() }
        for task in active { await task.value }
    }
    var working: Bool { jobs.contains { !$0.finished } }
}
public struct ArchiveToolsPage: View {
    public init() {}
    @State private var jobs = ArchiveJobs.shared
    @State private var format = "zip"
    @State private var password = ""
    @State private var aes = false
    @State private var volumeMB = 0
    @State private var excludeMacMetadata = true
    @State private var message: String?
    @State private var interrupted: [ArchiveRecovery.Record] = []
    public var body: some View {
        PageHeading(title: "压缩与解压", subtitle: "原生流式归档，按需处理文件；任务结束后不保留压缩引擎进程。")
        if !interrupted.isEmpty {
            Card(title: "上次中断的临时输出") {
                Text("原始文件和已完成输出均保留。可先查看临时内容，再决定是否移到废纸篓；任务不会自动重跑。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(interrupted) { record in
                    HStack {
                        Text(record.path).font(.caption).textSelection(.enabled)
                        Spacer()
                        Button("查看") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)]) }
                        Button("移到废纸篓") {
                            Task {
                                do {
                                    try await Task.detached(priority: .utility) { try ArchiveRecovery.discard(record) }.value
                                    interrupted = ArchiveRecovery.pending()
                                } catch { message = error.localizedDescription }
                            }
                        }
                    }
                }
            }
        }
        Card(title: "创建归档") {
            HStack {
                Picker("格式", selection: $format) { ForEach(["zip", "7z", "tar", "tar.gz", "tar.xz"], id: \.self) { Text($0.uppercased()).tag($0) } }.frame(width: 210)
                Toggle("排除 macOS 元数据", isOn: $excludeMacMetadata)
                Spacer()
                Button("选择文件并压缩…") { compress() }.buttonStyle(.borderedProminent)
            }
            if format == "zip" || format == "7z" {
                Picker("分卷大小", selection:$volumeMB) { Text("不分卷").tag(0); Text("100 MB").tag(100); Text("500 MB").tag(500); Text("1 GB").tag(1024); Text("2 GB").tag(2048) }.frame(maxWidth:350)
                HStack { SecureField("归档密码（留空则不加密）", text: $password).textFieldStyle(.roundedBorder).frame(maxWidth: 350); if format == "zip" { Toggle("使用 AES-256", isOn: $aes) } else { Text("AES-256 · 同时加密文件名").font(.caption).foregroundStyle(.secondary) } }
                Text("传统 ZIP 加密兼容性较好，AES-256 需要支持该算法的解压软件。密码仅用于本次任务，不保存到偏好或命令行。") .font(.caption).foregroundStyle(.secondary)
            } else { Text("密码加密适用于 ZIP 和 7z。") .font(.caption).foregroundStyle(.secondary) }
        }
        Card(title: "解压归档") {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("双击即解压到当前目录").font(.headline)
                    Text("支持 ZIP、加密 7z、RAR 和分卷。默认在当前目录创建独立文件夹，重名自动编号；仅需密码时询问。缺卷、密码错误或取消均保留原归档。") .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(); Button("选择归档并解压…") { extract() }
            }
            SecureField("解压密码（如需要）", text: $password).textFieldStyle(.roundedBorder).frame(maxWidth: 350)
            Text("每个归档最多 100,000 项，实际展开上限 50 GB；拒绝越界路径、外部链接和特殊设备文件。超出当前能力的格式会报错并保留原归档。") .font(.caption).foregroundStyle(.secondary)
        }
        Card(title: "任务队列") {
            Text("最多同时压缩一个、解压一个；每个 7-Zip 引擎最多请求两个工作线程、512 MiB 软预算，组件与引擎合计 768 MiB 软预算。定期检查，允许瞬时超调；超预算停止当前任务并保留原文件。") .font(.caption).foregroundStyle(.secondary)
            if jobs.jobs.isEmpty { Text("还没有归档任务。").foregroundStyle(.secondary) }
            ForEach(jobs.jobs) { job in
                HStack(alignment: .top) {
                    if !job.finished { ProgressView().controlSize(.small) }
                    VStack(alignment: .leading, spacing: 5) { Text(job.title).font(.headline); Text(job.state).font(.caption).foregroundStyle(.secondary).textSelection(.enabled); Text("\(Int(job.elapsed)) 秒 · \(job.progress.items) 项 · \(ByteCountFormatter.string(fromByteCount: job.progress.bytes, countStyle: .decimal)) · \(job.progress.phase)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        if let total = job.progress.total, total > 0 { ProgressView(value: min(1, Double(job.progress.bytes) / Double(total))) }
                        Text(job.output.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    Spacer()
                    if !job.finished { Button("取消") { jobs.cancel(job.id) } }
                    else if FileManager.default.fileExists(atPath: job.output.path) { Button("在访达查看") { NSWorkspace.shared.activateFileViewerSelecting([job.output]) } }
                }.padding(.vertical, 6)
                Divider()
            }
        }
        .alert("压缩与解压", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("知道了") { message = nil } } message: { Text(message ?? "") }
        .onDisappear { if !jobs.working { password = "" } }
        .task { interrupted = await Task.detached(priority: .utility) { ArchiveRecovery.pending() }.value }
    }
    private func compress() {
        let picker = NSOpenPanel(); picker.canChooseFiles = true; picker.canChooseDirectories = true; picker.allowsMultipleSelection = true; picker.prompt = "选择待压缩项目"
        guard picker.runModal() == .OK, !picker.urls.isEmpty else { return }
        let inputs = picker.urls
        let type = format, secret = ["zip", "7z"].contains(format) && !password.isEmpty ? password : nil, strong = aes, exclude = excludeMacMetadata
        password = ""
        ArchiveCommands.compress(inputs, format: type, password: secret, aes: strong, excludeMacMetadata: exclude, volumeMB:volumeMB)
    }
    private func extract() {
        let picker = NSOpenPanel(); picker.canChooseFiles = true; picker.canChooseDirectories = false; picker.allowsMultipleSelection = false; picker.prompt = "选择归档"
        guard picker.runModal() == .OK, let input = picker.url else { return }
        let secret = password.isEmpty ? nil : password; password = ""
        ArchiveCommands.extract(input, password: secret)
    }
}
