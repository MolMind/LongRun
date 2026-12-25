import SwiftUI

struct Welcome: View {
    @Environment(Navigation.self) private var nav
    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Brand().padding(.top, 13)
                    Spacer(minLength: 45)
                    VStack(spacing: 18) {
                        ZStack {
                            Image(systemName: "laptopcomputer").font(.system(size: 104, weight: .ultraLight))
                            Image("LongRunMark").resizable().scaledToFit().frame(width: 51, height: 51).offset(y: -4)
                            Image(systemName: "iphone").font(.system(size: 55, weight: .light))
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 9)).offset(x: 62, y: 26)
                        }
                        .foregroundStyle(Color.ink).padding(.bottom, 16).accessibilityHidden(true)
                        Text("连接你的 Mac").font(.title.bold())
                        Text("扫描 Mac 上的 LongRun 二维码即可连接。")
                            .multilineTextAlignment(.center).font(.subheadline).foregroundStyle(Color.muted)
                    }
                    .frame(maxWidth: .infinity)
                    Spacer(minLength: 52)
                    VStack(spacing: 10) {
                        Button {
                            nav.pairing = true
                        } label: {
                            Label("扫描连接", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(ActionButton()).accessibilityIdentifier("pair")
                    }
                    .padding(.bottom, 24)
                }
                .padding(.horizontal, 20)
                .frame(maxWidth: 550, minHeight: geo.size.height)
                .frame(maxWidth: .infinity)
            }.scrollIndicators(.hidden)
        }
    }
}
