import LotroKit
import SwiftUI

struct MainView: View {
    let model: LauncherModel

    var body: some View {
        HStack(spacing: 0) {
            BannerView(source: model.links.banner, target: model.links.bannerTarget).frame(width: 304).focusSection()
            VStack(spacing: 0) {
                HStack {
                    Text("News").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if let name = model.accountName {
                        Menu(name) {
                            Button("Sign Out") { model.signOut() }.disabled(!model.phase.isSettled)
                        }
                        .menuStyle(.borderlessButton)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityLabel("Account: \(name)")
                    }
                }
                .padding(.horizontal, 20).frame(height: 48)
                Divider()
                NewsView(items: model.news)
                Divider()
                FooterView(model: model)
                    .padding(.horizontal, 20).padding(.vertical, 16)
                    .frame(maxWidth: .infinity, minHeight: 84)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
            .background(Color(nsColor: .textBackgroundColor))
            .focusSection()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        // The hidden title bar adds its own 28 points to the window.
        .frame(width: 900, height: 512)
    }
}

struct NewsView: View {
    let items: [NewsItem]
    @Environment(\.openURL) private var openURL

    var body: some View {
        if items.isEmpty {
            Text("No news to show").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        Button { openURL(item.link) } label: { row(item) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(item.title), \(item.date.formatted(.dateTime.month(.wide).day()))")
                            .accessibilityHint("Opens in your browser")
                        if item.id != items.last?.id { Divider() }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func row(_ item: NewsItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.title).font(.headline)
            if !item.summary.isEmpty { Text(item.summary).foregroundStyle(.secondary).lineLimit(2) }
            Text(item.date, format: .dateTime.month().day()).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
