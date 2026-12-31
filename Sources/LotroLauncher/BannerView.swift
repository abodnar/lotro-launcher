import LotroKit
import SwiftUI

/// SSG's current promotion, over a blurred copy of itself.
struct BannerView: View {
    let source: URL?
    let target: URL?
    @State private var image: CGImage? = Self.sample
    @Environment(\.openURL) private var openURL

    /// Shown until the real one loads. Only screenshots set it.
    static var sample: CGImage?

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.16, green: 0.23, blue: 0.32), Color(red: 0.07, green: 0.10, blue: 0.14)], startPoint: .top, endPoint: .bottom)
            if let image {
                // Behind an overlay, so the picture's own size can't stretch the column.
                Color.clear
                    .overlay { Image(decorative: image, scale: 1).resizable().scaledToFill().padding(-40).blur(radius: 26).brightness(-0.18) }
                    .clipped()
                    .accessibilityHidden(true)
                let picture = Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
                    .frame(width: 264)
                    .clipShape(.rect(cornerRadius: 9))
                    .shadow(color: .black.opacity(0.45), radius: 12, y: 8)
                Group {
                    if let target {
                        Button { openURL(target) } label: { picture }
                            .buttonStyle(.plain)
                            .accessibilityLabel("LOTRO promotion")
                            .accessibilityHint("Opens in your browser")
                    } else {
                        picture
                    }
                }
                .padding(.top, 62)
            }
        }
        .clipped()
        .task(id: source) {
            guard let source else { return }
            await Self.keepCurrent(load: { await Self.load(source) }, show: { image = $0 }) { try await Task.sleep(for: $0) }
        }
    }

    /// Looks for a new picture until its task is cancelled. SSG puts each one at the same address, and how often is unknown.
    static func keepCurrent(load: () async -> CGImage?, show: (CGImage) -> Void, pause: (Duration) async throws -> Void) async {
        while !Task.isCancelled {
            let loaded = await load()
            guard !Task.isCancelled else { return }
            if let loaded { show(loaded) }
            guard (try? await pause(.seconds(loaded == nil ? 300 : 3600))) != nil else { return }
        }
    }

    /// One for every look, because each `URLSession` would stay in memory until the app quits.
    private nonisolated static let http = URLSessionHTTP()

    private nonisolated static func load(_ source: URL) async -> CGImage? {
        guard let url = try? secured(source), let (data, response) = try? await http.send(URLRequest(url: url)), response.statusCode == 200,
              let file = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(file, 0, nil)
        else { return nil }
        return trimmed(image)
    }

    /// Cuts off the frame drawn for the old launcher, including the shadow under its logo. A picture of any other size may not have one.
    nonisolated static func trimmed(_ image: CGImage) -> CGImage {
        guard image.width == 361, image.height == 518 else { return image }
        return image.cropping(to: CGRect(x: 14, y: 56, width: 347, height: 438)) ?? image
    }
}
