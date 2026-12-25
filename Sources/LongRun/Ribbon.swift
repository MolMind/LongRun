import SwiftUI

/// Crop the same B5 crossing to the space available for a decorative watermark.
struct Ribbon: View {
    var body: some View {
        GeometryReader { proxy in
            BrandMark(size: max(proxy.size.width, proxy.size.height * 2))
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .clipped().opacity(0.18).allowsHitTesting(false).accessibilityHidden(true)
    }
}
