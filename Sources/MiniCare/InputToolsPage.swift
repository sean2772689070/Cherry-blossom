import SwiftUI
import AppKit
import ApplicationServices
import CherryToolsCore
import MiniCareUI
import UniformTypeIdentifiers

@MainActor enum ToolsAgentLifecycle {
    static var url:URL { ToolsBundle.agent }
    static func apply() {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.toolsChanged"),object:nil,userInfo:nil,deliverImmediately:true)
        guard !NSWorkspace.shared.runningApplications.contains(where:{$0.bundleIdentifier=="local.sean.MiniCare.tools"}) else{return}
        let config=NSWorkspace.OpenConfiguration();config.activates=false;NSWorkspace.shared.openApplication(at:url,configuration:config)
    }
}
struct InputToolsPage:View {
    @State private var settings=CompanionSettings.load()
    @State private var message:String?
    @State private var readiness = "等待工具组件回应"
    @State private var nonce = UUID().uuidString
    var body:some View {
        PageHeading(title:"鼠标滚动",subtitle:"鼠标滚轮独立处理，保留触控板原生滚动；只在滚动期间执行平滑计算。")
        Card(title: "实际运行状态") {
            Text(readiness).font(.callout)
            Text("保存后将设置发送给独立工具组件；以下测试区反映最终收到的滚动，不额外安装全局监听。").font(.caption).foregroundStyle(.secondary)
            Button("重新检查") { check() }
        }
        Card(title: "滚动测试") { ScrollTestArea().frame(height: 150).clipShape(RoundedRectangle(cornerRadius: 8)) }
        Card(title:"滚动设置") {
            Toggle("启用鼠标滚动优化",isOn:$settings.mouse.enabled)
            HStack {Toggle("垂直反向",isOn:$settings.mouse.reverseVertical);Toggle("水平反向",isOn:$settings.mouse.reverseHorizontal)}
            HStack {Toggle("垂直平滑",isOn:$settings.mouse.smoothVertical);Toggle("水平平滑",isOn:$settings.mouse.smoothHorizontal)}
            slider("速度",value:$settings.mouse.speed,range:0.1...5)
            slider("步长",value:$settings.mouse.step,range:1...100)
            slider("缓动",value:$settings.mouse.duration,range:0.5...10)
            Text("Shift 暂停平滑 · Option 加速 · Command 使用原生滚动").font(.caption).foregroundStyle(.secondary)
            HStack {Button("辅助功能设置"){NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)};Spacer();Button("保存设置"){save()}.buttonStyle(.borderedProminent)}
        }
        Card(title: "应用例外") {
            Text("这些应用使用原生滚动，不执行反向或平滑。").font(.caption).foregroundStyle(.secondary)
            ForEach(settings.mouse.excludedBundleIDs, id: \.self) { id in
                HStack { Text(id).font(.callout); Spacer(); Button("移除") { settings.mouse.excludedBundleIDs.removeAll { $0 == id }; save() } }
            }
            Button("选择应用加入例外…") {
                let picker = NSOpenPanel(); picker.canChooseDirectories = false; picker.allowedContentTypes = [.application]
                if picker.runModal() == .OK, let url = picker.url, let id = Bundle(url: url)?.bundleIdentifier, !settings.mouse.excludedBundleIDs.contains(id) { settings.mouse.excludedBundleIDs.append(id); save() }
            }
        }
        .task { check() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("local.sean.MiniCare.agentReadinessReply"))) { note in
            guard note.object as? String == nonce, let pid = note.userInfo?["pid"] as? Int,
                  NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "local.sean.MiniCare.tools" && $0.processIdentifier == pid }) else { return }
            readiness = note.userInfo?["active"] as? Bool == true ? "已生效 · 独立事件线程正在处理滚动" : note.userInfo?["trusted"] as? Bool == true ? "已授权 · 当前未启用滚动处理" : "组件已连接 · 尚需辅助功能授权"
        }
        .onChange(of:settings.mouse.enabled){_,_ in save()}
        .alert("鼠标工具",isPresented:Binding(get:{message != nil},set:{if !$0{message=nil}})){Button("知道了"){message=nil}}message:{Text(message ?? "")}
    }
    private func slider(_ title:String,value:Binding<Double>,range:ClosedRange<Double>)->some View{HStack{Text(title).frame(width:60,alignment:.leading);Slider(value:value,in:range);Text(value.wrappedValue,format:.number.precision(.fractionLength(2))).monospacedDigit().frame(width:45)}}
    private func check() {
        nonce = UUID().uuidString
        readiness = "等待工具组件回应；若持续无回应，请检查工具组件是否启动"
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.sean.MiniCare.agentReadiness"), object: nonce, userInfo: nil, deliverImmediately: true)
    }
    private func save(){do{try settings.save();ToolsAgentLifecycle.apply(); check()}catch{message=error.localizedDescription}}
}
