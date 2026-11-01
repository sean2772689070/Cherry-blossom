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
    }
}

