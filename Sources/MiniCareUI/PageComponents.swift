import SwiftUI
public struct PageHeading: View {
    let title: String
    let subtitle: String
    public init(title:String,subtitle:String) {self.title=title;self.subtitle=subtitle}
    public var body: some View {
        VStack(alignment: .leading, spacing: 8) { Text(title).font(.system(size: 26, weight: .semibold)); Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary) }
    }
}

public struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content
    public init(title:String?=nil,@ViewBuilder content:()->Content) {self.title=title;self.content=content()}
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title { Text(title).font(.headline) }
            content
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(CareTheme.surface, in: RoundedRectangle(cornerRadius: CareTheme.radius))
        .overlay { RoundedRectangle(cornerRadius: CareTheme.radius).strokeBorder(CareTheme.line.opacity(0.4), lineWidth: 0.5) }
    }
}

public struct CareNotice: View {
    @Binding private var message: String?
    public init(message: Binding<String?>) { _message = message }
    public var body: some View {
        if let message {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(message).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Button { self.message = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭操作提示")
            }.padding(14).background(CareTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .contain)
        }
    }
}

