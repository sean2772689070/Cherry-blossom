import MiniCareDevelopment
import SwiftUI
import AppKit
import MiniCareUI

struct DeveloperEnvironmentsPage: View {
    @State private var snapshot: DevelopmentSnapshot?
    @State private var loading = false
    @State private var message: String?
    @State private var updates = DevelopmentUpdateStorage.load()
    @State private var checkingUpdates = false
    @State private var automaticUpdates = DevelopmentUpdateStorage.automatic
    @ObservedObject private var operations = DevelopmentOperationsModel.shared
    @State private var review: [DevelopmentJobRequest] = []
    @State private var selected: Set<String> = []
    @State private var reviewDetail = ""

    var body: some View {
        PageHeading(title: "开发环境", subtitle: "Python 由 uv 管理，其余受支持工具由 mise 管理；更新在独立后台队列中运行。")
        if let text = message ?? operations.message {
            Card {
                HStack(alignment: .top) {
                    Text(text).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("关闭提示") { message = nil; operations.message = nil }
                }
            }
        }
        if !review.isEmpty { reviewCard.id("development-review") }
        if !operations.jobs.isEmpty { queueCard }
        Card {
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("一个管理来源，一个全局默认").font(.headline)
                    Text("独立环境接管并复检后再迁移清理；Homebrew 依赖、Xcode 和系统环境保留原管理方式。")
                        .font(.callout).foregroundStyle(.secondary)
                    if let snapshot {
                        Text("\(snapshot.environments.filter(\.isPresent).count) 项环境 · \(snapshot.attentionCount) 项待处理 · \(snapshot.date.formatted(date: .omitted, time: .shortened)) 更新")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if operations.activeCount > 0 {
                        Text("后台任务运行中，环境清单将在队列结束后刷新。").font(.caption).foregroundStyle(CareTheme.accent)
                    }
                }
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
                Button("刷新") { Task { await refresh() } }.disabled(loading || checkingUpdates)
            }
        }
        if let snapshot {
            if !snapshot.issues.isEmpty {
                Card(title: "检测未完成") {
                    ForEach(snapshot.issues, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
                }
            }
            managerStatus(snapshot)
            updateSettings(snapshot)
            legacyCard(snapshot)
            ForEach(snapshot.environments.filter(\.isPresent)) { environment in
                DevelopmentEnvironmentCard(environment: environment, updates: updates?.matches(environment), update: { release in
                    guard let updates else { return }
                    do { preview([.language(try DevelopmentPlanner.updatePlan(tool: environment.tool, release: release, snapshot: snapshot, report: updates))]) }
                    catch { message = error.localizedDescription }
                }, canManage: !loading && !checkingUpdates && snapshot.issues.isEmpty && snapshot.managers[environment.tool.manager.rawValue] != nil) { version in
                    do { preview([.language(try DevelopmentPlanner.plan(tool: environment.tool, version: version, snapshot: snapshot))]) }
                    catch { message = error.localizedDescription }
                }
            }
            if !snapshot.platformSDKs.isEmpty {
                Card(title: "平台 SDK · 保留原管理方式") {
                    ForEach(snapshot.platformSDKs) { sdk in
                        Text("\(sdk.source) · \(sdk.version)").font(.callout)
                        Text(sdk.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            Card { Text("全局默认不覆盖项目自己的版本声明；已有终端和 IDE 在更新完成后需要重新打开。任务失败会保留记录，可单独重试，其他任务继续执行。")
                .font(.caption).foregroundStyle(.secondary) }
        }
        Color.clear.frame(height: 0)
            .task {
                operations.start(); await refresh()
                if automaticUpdates, operations.activeCount == 0, let snapshot { await checkUpdates(snapshot, force: false) }
            }
            .onChange(of: operations.completionToken) { _, _ in
                updates = DevelopmentUpdateStorage.load()
                if operations.activeCount == 0 {
                    Task {
                        await refresh(); updates = DevelopmentUpdateStorage.load()
                        if automaticUpdates, updates?.catalogNeedsRefresh == true, let snapshot { await checkUpdates(snapshot, force: false) }
                    }
                }
            }
    }

    private var reviewCard: some View {
        Card(title: "确认后台任务") {
            ForEach(review, id: \.key) { request in
                Toggle(isOn: Binding(get: { selected.contains(request.key) }, set: { if $0 { selected.insert(request.key) } else { selected.remove(request.key) } })) {
                    Text(request.title).font(.callout)
                }
            }
            Text(reviewDetail.isEmpty ? "语言使用原 mise / uv 更新；管理工具使用原安装来源更新。检测到终端入口覆盖时，会先备份再修复专属配置区块。" : reviewDetail)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if review.contains(where: { $0.channel == .preview }) {
                Text("所选包含预览版，执行后将成为全局默认。批量推荐更新不会自动选择预览版。")
                    .font(.callout).foregroundStyle(CareTheme.accent)
            }
            HStack {
                Button("取消选择") { review = []; selected = [] }
                Spacer()
                Button("加入后台队列（\(selected.count)）") {
                    let requests = review.filter { selected.contains($0.key) }; review = []; selected = []
                    Task { await operations.enqueue(requests) }
                }.buttonStyle(.borderedProminent).disabled(selected.isEmpty)
            }
        }
    }

    private var queueCard: some View {
        Card(title: "后台任务 · \(operations.activeCount) 项处理中") {
            HStack {
                Text("切换页面或关闭主窗口后继续运行。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if operations.activeCount > 0 { Button("唤起队列") { operations.resume() } }
                Button("清除完成记录") { Task { await operations.clearFinished() } }
            }
            ForEach(operations.jobs.filter { $0.status.active }) { job in jobRow(job) }
            let history = operations.jobs.filter { !$0.status.active }.reversed()
            if !history.isEmpty {
                DisclosureGroup("已完成和失败记录（\(history.count)）") {
                    ForEach(Array(history.prefix(50))) { job in jobRow(job) }
                }
            }
        }
    }

    private func jobRow(_ job: DevelopmentJob) -> some View {
        let recovered = operations.jobs.contains { $0.created > job.created && $0.request.key == job.request.key && $0.request.version == job.request.version && $0.status == .succeeded }
        let failed = [.failed, .interrupted, .attention].contains(job.status)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                if job.status == .running { ProgressView().controlSize(.small) }
                Text(job.request.title).font(.callout.weight(.medium))
                Spacer()
                Text(failed && recovered ? "后续重试已完成" : job.status.title).font(.caption).foregroundStyle(.secondary)
                if job.status == .queued { Button("取消") { Task { await operations.cancel(job) } } }
                if failed && !recovered { Button("重试") { Task { await operations.retry(job) } } }
            }
            Text(failed && recovered ? "后续任务已成功完成，保留本次原始记录供核对。" : job.status == .failed ? "本次操作未完成；展开执行详情查看原因，修复后可单独重试。" : job.message)
                .font(.caption).foregroundStyle(job.status == .failed && !recovered ? Color.red : .secondary).textSelection(.enabled)
            if !job.output.isEmpty {
                DisclosureGroup("执行详情") {
                    if job.status == .failed { Text(job.message).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
                    Text(job.output).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                }
            }
        }.padding(.vertical, 6)
    }

    private func preview(_ requests: [DevelopmentJobRequest], detail: String = "") {
        review = requests; selected = Set(requests.map(\.key)); reviewDetail = detail
        if requests.isEmpty { message = "当前没有可加入队列的更新。" }
        else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NotificationCenter.default.post(name: Notification.Name("local.sean.MiniCare.developmentReview"), object: nil)
            }
        }
    }

    private func updateSettings(_ snapshot: DevelopmentSnapshot) -> some View {
        Card(title: "版本更新") {
            HStack {
                Toggle("每天自动检测", isOn: $automaticUpdates)
                    .onChange(of: automaticUpdates) { _, value in DevelopmentUpdateStorage.automatic = value }
                Spacer()
                if checkingUpdates { ProgressView().controlSize(.small) }
                Button("立即检测") { Task { await checkUpdates(snapshot, force: true) } }.disabled(loading || checkingUpdates || operations.activeCount > 0)
                Button("批量更新…") { prepareBatch(snapshot) }.disabled(checkingUpdates || loading || updates == nil)
            }
            Text("批量优先更新 mise / uv 本身，再更新推荐的 LTS 或稳定版；预览版单独选择，安装期间不弹出阻塞窗口。")
                .font(.caption).foregroundStyle(.secondary)
            if let updates {
                Text("上次检测：\(updates.checkedAt.formatted()) · \(updates.updateCount) 项更新")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func prepareBatch(_ snapshot: DevelopmentSnapshot) {
        guard let updates else { return }
        do {
            var requests = (updates.managers ?? []).filter(\.available).map(DevelopmentJobRequest.manager)
            for environment in snapshot.environments {
                if let release = updates.matches(environment)?.recommended {
                    requests.append(.language(try DevelopmentPlanner.updatePlan(tool: environment.tool, release: release, snapshot: snapshot, report: updates)))
                }
            }
            preview(requests)
        } catch { message = error.localizedDescription }
    }

    private func managerStatus(_ snapshot: DevelopmentSnapshot) -> some View {
        Card(title: "管理工具") {
            ForEach(["mise", "uv"], id: \.self) { name in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(name).font(.headline)
                        if let item = updates?.managers?.first(where: { $0.name == name }) {
                            Text("\(item.current) · \(item.source)").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if item.available {
                                Text("可更新至 \(item.latest ?? "")").font(.caption).foregroundStyle(CareTheme.accent)
                                Button("更新…") { preview([.manager(item)], detail: "\(item.name) 由 \(item.source) 安装，将沿用该来源更新，成功后核对实际版本。") }
                            }
                            if let issue = item.issue { Text(issue).font(.caption).foregroundStyle(CareTheme.accent) }
                        }
                    }
                    Text(snapshot.managers[name] ?? "未找到管理工具").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if snapshot.environments.contains(where: \.hasRuntimeMismatch) {
                Button("修复终端入口…") {
                    do {
                        let plan = try DevelopmentTerminalRepair.prepare(snapshot: snapshot)
                        preview([.terminal(plan)], detail: "备份并维护 \(plan.path) 的专属区块，语法检查通过后写入并复检。\n\n" + plan.snippet)
                    } catch { message = error.localizedDescription }
                }
            }
        }
    }

    private func legacyCard(_ snapshot: DevelopmentSnapshot) -> some View {
        let candidates = DevelopmentLegacyService.candidates(snapshot: snapshot)
        return Card(title: "旧独立环境迁移清理") {
            Text("先验证替代环境，再移除旧安装。Homebrew 依赖、Xcode、系统环境、项目数据和包管理器自身的共享工具链不在清理范围。")
                .font(.caption).foregroundStyle(.secondary)
            if candidates.isEmpty { Text("未发现可迁移清理的旧独立安装。").font(.callout) }
            ForEach(candidates) { candidate in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(candidate.title).font(.callout.weight(.medium)); Spacer()
                        Button("迁移并移除…") { preview([.legacy(candidate.id)], detail: candidate.path + "\n" + candidate.detail) }.disabled(!candidate.ready)
                    }
                    Text(candidate.path).font(.caption).textSelection(.enabled)
                    Text(candidate.detail)
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 5)
            }
            if candidates.filter(\.ready).count > 1 {
                Button("批量迁移清理…") { preview(candidates.filter(\.ready).map { .legacy($0.id) }, detail: candidates.filter(\.ready).map { $0.title + "：" + $0.detail }.joined(separator: "\n")) }
            }
        }
    }

    @MainActor private func checkUpdates(_ snapshot: DevelopmentSnapshot, force: Bool) async {
        guard !checkingUpdates else { return }; checkingUpdates = true
        defer { checkingUpdates = false }
        do { updates = try await DevelopmentUpdateService.shared.check(snapshot: snapshot, force: force) }
        catch { message = error.localizedDescription }
    }
    @MainActor private func refresh() async {
        guard !loading else { return }; loading = true
        defer { loading = false }
        do { snapshot = try await DevelopmentEnvironmentService.shared.scan() }
        catch { snapshot = nil; message = error.localizedDescription }
    }
}

private struct DevelopmentEnvironmentCard: View {
    let environment: DevelopmentEnvironment
    let updates: DevelopmentToolUpdates?
    let update: (DevelopmentRelease) -> Void
    let canManage: Bool
    let choose: (String) -> Void
    @State private var selected = ""
    private var selection: String { environment.selectableVersions.contains(selected) ? selected : environment.suggestedVersion ?? "" }

    var body: some View {
        Card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(environment.tool.title).font(.headline)
                    Text(environment.externalDependency ? "Homebrew 依赖 · 保留原管理方式" : "\(environment.tool.manager.rawValue) 管理 · 全局默认 \(environment.defaultVersion)")
                        .font(.callout).textSelection(.enabled)
                }
                Spacer()
                Label(environment.issues.isEmpty ? "已核对" : "待处理", systemImage: environment.issues.isEmpty ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.caption).foregroundStyle(environment.issues.isEmpty ? .secondary : CareTheme.accent)
            }
            if let probe = environment.probe, probe.succeeded {
                VStack(alignment: .leading, spacing: 4) {
                    Text("实际运行：\(probe.versionOutput)").font(.caption).textSelection(.enabled)
                    Text(probe.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } else { Text("登录 shell 中未检测到可运行入口。").font(.caption).foregroundStyle(.secondary) }
            ForEach(environment.issues, id: \.self) { issue in
                Label(issue, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(CareTheme.accent)
            }
            if let updates {
                if let issue = updates.issue {
                    Label("更新检测失败：" + issue, systemImage: "wifi.exclamationmark").font(.caption).foregroundStyle(CareTheme.accent)
                } else {
                    if let recommended = updates.recommended {
                        Label("可更新：\(updates.current) → \(recommended.version) · \(recommended.channel.title)", systemImage: "arrow.up.circle")
                            .font(.callout.weight(.medium)).foregroundStyle(CareTheme.accent)
                    }
                    ForEach(updates.releases.filter { release in release.channel != .stable || !updates.releases.contains { $0.channel == .lts && $0.version == release.version } }) { release in
                        HStack {
                            Text("\(release.channel.title)：\(release.version)").font(.caption)
                            Spacer()
                            if updates.canUpdate(to: release) {
                                Button(release.channel == .preview ? "预览更新…" : "通过 \(environment.tool.manager.rawValue) 更新…") { update(release) }
                                    .disabled(!canManage)
                            }
                        }
                    }
                }
            } else if environment.managed, !environment.externalDependency, environment.configuredVersions.isEmpty {
                Text("先统一管理来源，再检测版本更新。").font(.caption).foregroundStyle(.secondary)
            }
            if environment.managed, !environment.externalDependency, !environment.selectableVersions.isEmpty {
                HStack {
                    Picker("默认版本", selection: Binding(get: { selection }, set: { selected = $0 })) {
                        ForEach(environment.selectableVersions, id: \.self) { Text($0).tag($0) }
                    }.frame(maxWidth: 330)
                    Button(environment.tool == .python ? "统一到 uv…" : "统一到 mise…") { choose(selection) }
                        .disabled(!canManage || selection.isEmpty)
                }
            }
            if !environment.installations.isEmpty {
                DisclosureGroup("\(environment.installations.count) 个安装来源与版本") {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(environment.installations) { installation in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(installation.version) · \(installation.source)").font(.caption.weight(.medium))
                                Text(installation.path).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        Text("保留旧版本不等于同时启用。Homebrew、Xcode 和项目引用的副本不在这里自动卸载。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 10)
                }
            }
        }
    }
}
