import SwiftUI
import Charts
import MiniCareCore

public struct CareNetworkChart: View {
    let history: [MetricPoint]
    let compact: Bool
    public init(history: [MetricPoint], compact: Bool = false) { self.history = history; self.compact = compact }
    public var body: some View {
        Chart(history) { point in
            AreaMark(x: .value("时间", point.date), yStart: .value("中线", 0), yEnd: .value("下载", -point.download / 1000), series: .value("方向", "下载"))
                .foregroundStyle(CareTheme.accent.opacity(0.16)).interpolationMethod(.linear)
            LineMark(x: .value("时间", point.date), y: .value("下载", -point.download / 1000), series: .value("方向", "下载"))
                .foregroundStyle(CareTheme.accent).lineStyle(StrokeStyle(lineWidth: 1.8)).interpolationMethod(.linear)
            AreaMark(x: .value("时间", point.date), yStart: .value("中线", 0), yEnd: .value("上传", point.upload / 1000), series: .value("方向", "上传"))
                .foregroundStyle(CareTheme.secondarySeries.opacity(0.13)).interpolationMethod(.linear)
            LineMark(x: .value("时间", point.date), y: .value("上传", point.upload / 1000), series: .value("方向", "上传"))
                .foregroundStyle(CareTheme.secondarySeries).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3])).interpolationMethod(.linear)
        }
        .chartYScale(domain: -bound...bound)
        .chartXAxis(.hidden)
        .chartYAxis {
            if !compact {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel { if let rate = value.as(Double.self) { Text(abs(rate), format: .number.precision(.fractionLength(0))) } }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: compact ? 100 : 150)
        .accessibilityLabel("网络速度趋势，上传为上半区虚线，下载为下半区实线")
    }
    private var bound: Double { max(1, history.reduce(0) { max($0, max($1.download, $1.upload) / 1000) } * 1.15) }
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
