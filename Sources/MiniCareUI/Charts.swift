import SwiftUI
import Charts
import MiniCareCore

public struct CareNetworkChart: View {
    private let samples: [MetricPoint]
    private let bound: Double
    let compact: Bool
    public init(history: [MetricPoint], compact: Bool = false) {
        samples = history.filter { $0.networkReady && $0.download.isFinite && $0.upload.isFinite && $0.download >= 0 && $0.upload >= 0 }
        bound = max(1_000, samples.reduce(0) { max($0, max($1.download, $1.upload)) } * 1.15)
        self.compact = compact
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        Chart {
            if samples.count > 1 {
                RuleMark(y: .value("零速率", 0)).foregroundStyle(CareTheme.line).accessibilityHidden(true)
            }
            ForEach(samples) { point in
            AreaMark(x: .value("时间", point.date), yStart: .value("中线", 0), yEnd: .value("下载", -point.download), series: .value("方向", "下载"))
                .foregroundStyle(CareTheme.accent.opacity(0.16)).interpolationMethod(.linear)
                .accessibilityHidden(true)
            LineMark(x: .value("时间", point.date), y: .value("下载", -point.download), series: .value("方向", "下载"))
                .foregroundStyle(CareTheme.accent).lineStyle(StrokeStyle(lineWidth: 1.8)).interpolationMethod(.linear)
                .accessibilityLabel("下载")
                .accessibilityValue(Format.rate(point.download))
            AreaMark(x: .value("时间", point.date), yStart: .value("中线", 0), yEnd: .value("上传", point.upload), series: .value("方向", "上传"))
                .foregroundStyle(CareTheme.secondarySeries.opacity(0.13)).interpolationMethod(.linear)
                .accessibilityHidden(true)
            LineMark(x: .value("时间", point.date), y: .value("上传", point.upload), series: .value("方向", "上传"))
                .foregroundStyle(CareTheme.secondarySeries).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3])).interpolationMethod(.linear)
                .accessibilityLabel("上传")
                .accessibilityValue(Format.rate(point.upload))
            }
        }
        .chartYScale(domain: -bound...bound)
        .chartXAxis(.hidden)
        .chartYAxis {
            if !compact {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel { if let rate = value.as(Double.self) { Text(Format.rate(abs(rate))) } }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: compact ? 100 : 150)
        .accessibilityLabel("网络速度趋势，上传为上半区虚线，下载为下半区实线")
        .overlay {
            if samples.count < 2 { Text("等待有效网络采样后显示趋势").font(.system(size: 11)).foregroundStyle(.secondary) }
        }
        if compact, samples.count > 1, let first = samples.first, let last = samples.last {
            HStack {
                Text("最近 \(max(1, Int(last.date.timeIntervalSince(first.date)))) 秒")
                Spacer()
                Text("量程 ±\(Format.rate(bound))")
            }.font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
        }
        }
    }
}

public struct CareUsageChart: View {
    let history: [MetricPoint]
    public init(history: [MetricPoint]) { self.history = history }
    public var body: some View {
        Chart(history) { point in
            LineMark(x: .value("时间", point.date), y: .value("占用", point.cpu), series: .value("指标", "CPU"))
                .foregroundStyle(CareTheme.accent).lineStyle(StrokeStyle(lineWidth: 2)).interpolationMethod(.linear)
            LineMark(x: .value("时间", point.date), y: .value("占用", point.memory), series: .value("指标", "内存"))
                .foregroundStyle(CareTheme.secondarySeries).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3])).interpolationMethod(.linear)
        }.chartYScale(domain: 0...100).chartXAxis(.hidden).chartLegend(.hidden).frame(height: 150)
        .accessibilityLabel("CPU 与内存使用率，百分之零到一百")
    }
}

public struct CareCPUChart: View {
    let history: [MetricPoint]
    public init(history: [MetricPoint]) { self.history = history }
    public var body: some View {
        Chart(history) { point in
            AreaMark(x: .value("时间", point.date), y: .value("CPU", point.cpu))
                .foregroundStyle(CareTheme.accent.opacity(0.045)).interpolationMethod(.linear)
            LineMark(x: .value("时间", point.date), y: .value("CPU", point.cpu))
                .foregroundStyle(CareTheme.accent).lineStyle(StrokeStyle(lineWidth: 1.6)).interpolationMethod(.linear)
        }
        .chartYScale(domain: 0...100).chartXAxis(.hidden)
        .chartYAxis { AxisMarks(values: [0, 50, 100]) { _ in AxisGridLine(); AxisValueLabel() } }
        .chartLegend(.hidden).frame(height: 135)
        .accessibilityLabel("CPU 使用率，百分之零到一百")
    }
}
