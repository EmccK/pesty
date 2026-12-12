import SwiftUI

struct ClipPreviewView: View {
    let item: ClipItem

    @State private var loadedImage: NSImage?
    @State private var loadedText: String?
    @State private var isLoaded = false

    private var store: ClipboardStore { ClipboardStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: item.type.symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(item.type.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayTitle)
                        .font(.headline)
                        .lineLimit(2)
                    Text(item.type.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            ScrollView {
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(20)
        .frame(minWidth: 400, minHeight: 260)
        .task(id: item.id) { await loadContent() }
    }

    @ViewBuilder
    private var preview: some View {
        switch item.type {
        case .image:
            if let image = loadedImage ?? ClipPreviewProvider.cachedImage(for: item) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoaded {
                unavailable(L("The original image is no longer available."))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .color:
            VStack(alignment: .leading, spacing: 12) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(hex: item.colorHex ?? "#000000") ?? .black)
                    .frame(height: 180)
                Text(item.colorHex ?? L("Color"))
                    .font(.system(.title3, design: .monospaced))
                    .textSelection(.enabled)
            }
        case .file:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(item.fileURLs, id: \.self) { value in
                    let url = URL(string: value)
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "doc")
                            .foregroundStyle(.secondary)
                        Text(url?.path ?? value)
                            .textSelection(.enabled)
                    }
                }
            }
        case .text, .richText, .link:
            if let text = loadedText ?? item.text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 14))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if isLoaded {
                unavailable(L("This clip has no text to preview."))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Loads full images and spilled text blobs once off the main thread so
    /// opening and live-resizing the Preview window never hits disk in `body`.
    private func loadContent() async {
        isLoaded = false
        switch item.type {
        case .image:
            loadedText = nil
            if let url = store.imageURL(for: item) {
                loadedImage = await Task.detached(priority: .userInitiated) {
                    NSImage(contentsOf: url)
                }.value
            } else {
                loadedImage = nil
            }
        case .text, .richText, .link:
            loadedImage = nil
            if item.textFileName == nil, let inline = item.text {
                loadedText = inline
            } else if let name = item.textFileName {
                let url = store.blobsDirectory.appendingPathComponent(name)
                let fallback = item.text ?? item.textPrefix
                loadedText = await Task.detached(priority: .userInitiated) {
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                          let string = String(data: data, encoding: .utf8) else {
                        return fallback
                    }
                    return string
                }.value
            } else {
                loadedText = item.text ?? item.textPrefix
            }
        case .color, .file:
            loadedImage = nil
            loadedText = nil
        }
        isLoaded = true
    }

    private func unavailable(_ message: String) -> some View {
        ContentUnavailableView(L("Preview Unavailable"),
                               systemImage: "eye.slash",
                               description: Text(message))
    }
}
