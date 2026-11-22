import SwiftUI
import UIKit

struct CinemaButtonStyle: ButtonStyle {
    var prominent = false
    var horizontalInset: CGFloat = 10
    func makeBody(configuration: Configuration) -> some View {
        CinemaButtonBody(configuration: configuration, prominent: prominent, horizontalInset: horizontalInset)
    }
}

private struct CinemaButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    let horizontalInset: CGFloat
    @Environment(\.isFocused) private var focused
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        configuration.label
            .padding(.horizontal, prominent ? 18 : horizontalInset)
            .padding(.vertical, 10)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(prominent ? Theme.background : Theme.text)
            .background(prominent ? Theme.text : focused ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(focused ? .white : .clear, lineWidth: 3)
                    .padding(-4)
            }
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.65 : 1)
    }
}

@MainActor
private enum LogoImageCache {
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private static var inFlight: [URL: Task<UIImage?, Never>] = [:]

    static func cached(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func load(url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        if let existing = inFlight[url] { return await existing.value }
        let task = Task<UIImage?, Never> {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let image = UIImage(data: data) else { return nil }
                return image
            } catch {
                return nil
            }
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image {
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            cache.setObject(image, forKey: url as NSURL, cost: max(cost, 1))
        }
        return image
    }
}

struct ChannelLogo: View {
    let channel: Channel
    var size: CGFloat = Theme.logoSize
    @State private var image: UIImage?
    private var logoURL: URL? { channel.logo.flatMap(URL.init(string:)) }

    var body: some View {
        Group {
            if let image = image ?? logoURL.flatMap(LogoImageCache.cached(for:)) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "tv").resizable().scaledToFit().padding(5)
                    .foregroundStyle(Theme.accent)
            }
        }
        .frame(width: size, height: size)
        .padding(6).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
        .task(id: logoURL) {
            guard let url = logoURL else { image = nil; return }
            if let cached = LogoImageCache.cached(for: url) {
                image = cached
                return
            }
            image = nil
            let loaded = await LogoImageCache.load(url: url)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

struct StatusBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text(message).font(Theme.detailFont).lineLimit(3)
            Spacer(minLength: 4)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(CinemaButtonStyle()).accessibilityLabel("Dismiss message")
        }.padding(Theme.contentInset).background(Color.orange.opacity(0.1))
    }
}
