import LotroKit
import SwiftUI

struct MainView: View {
    let model: LauncherModel

    @State private var isShowingAlerts = false

    var body: some View {
        HStack(spacing: 0) {
            BannerView(source: model.links.banner, target: model.links.bannerTarget).frame(width: 304).focusSection()
            VStack(spacing: 0) {
                HStack {
                    Text("News").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    if model.isBullroarer {
                        Label("Bullroarer, SSG's test server", systemImage: "hammer.fill")
                            .font(.callout.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.orange.opacity(0.22), in: .capsule)
                            .accessibilityElement(children: .combine)
                    }
                    Spacer()
                    if let name = model.accountName {
                        Menu(name) { AccountMenu(model: model) }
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
        .onChange(of: model.offersBullroarerDeletion, initial: true) {
            // Not in the middle of drawing the window.
            if model.offersBullroarerDeletion { Task { offerBullroarerDeletion(model) } }
        }
        .onChange(of: model.alert?.id, initial: true) {
            // Whoever shows one goes on with the next.
            guard model.alert != nil, !isShowingAlerts else { return }
            isShowingAlerts = true
            Task {
                await showAlert(model)
                isShowingAlerts = false
            }
        }
    }
}

struct AccountMenu: View {
    let model: LauncherModel

    var body: some View {
        Group {
            if model.isOneOfSeveral {
                ForEach(model.accounts) { account in
                    Toggle(account.username, isOn: Binding { model.isCurrent(account) } set: { _ in model.switchAccount(to: account) })
                }
                Divider()
            }
            Button("Add Account…") { model.addAccount() }.disabled(!model.canAddAccount)
            SignOutButton(model: model)
        }
        .disabled(!model.phase.isSettled)
    }
}

/// Says whom it's for once there's more than one account.
struct SignOutButton: View {
    let model: LauncherModel

    var body: some View {
        Group {
            if model.isOneOfSeveral, let name = model.accountName {
                Button("Sign Out of “\(name)”") { model.signOut() }
            } else {
                Button("Sign Out") { model.signOut() }
            }
        }
        .disabled(model.accountName == nil || !model.phase.isSettled)
    }
}

/// Tab stops here once, and the arrow keys go through the items. SwiftUI would stop at every item, starting in the middle of a long list.
struct NewsView: View {
    let items: [NewsItem]
    /// The item that Tab stops at.
    @State private var current: NewsItem.ID?
    @FocusState private var focused: NewsItem.ID?
    @Environment(\.openURL) private var openURL

    var body: some View {
        if items.isEmpty {
            Text("No news to show").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    // Not a lazy one, which wouldn't have the next item yet.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            row(item)
                                .focusable(item.id == (items.contains { $0.id == current } ? current : items.first?.id), interactions: .activate)
                                .focused($focused, equals: item.id)
                                .onKeyPress(.space) { openURL(item.link); return .handled }
                                .onTapGesture { openURL(item.link) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(item.isAlert ? Text("Alert: \(item.title), \(item.date.formatted(.dateTime.month(.wide).day()))") : Text("\(item.title), \(item.date.formatted(.dateTime.month(.wide).day()))"))
                                .accessibilityHint("Opens in your browser")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { openURL(item.link) }
                            if item.id != items.last?.id { Divider() }
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .accessibilityLabel("News")
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard let index = items.firstIndex(where: { $0.id == focused }) else { return .ignored }
                    let next = index + (press.key == .upArrow ? -1 : 1)
                    guard items.indices.contains(next) else { return .handled }
                    current = items[next].id
                    // It can take the focus only once it's the current one.
                    Task {
                        focused = current
                        scroller.scrollTo(current)
                    }
                    return .handled
                }
            }
        }
    }

    private func row(_ item: NewsItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if item.isAlert { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                Text(item.title)
            }
            .font(.headline)
            if !item.summary.isEmpty { Text(item.summary).foregroundStyle(.secondary).lineLimit(2) }
            Text(item.date, format: .dateTime.month().day()).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
