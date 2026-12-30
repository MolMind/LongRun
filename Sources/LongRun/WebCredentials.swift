import SwiftUI
import LongRunCore
import LongRunCodex

struct WebCredentials: View {
    @ObservedObject var model: PanelModel
    let id: UUID?
    @State private var email = ""
    @State private var password = ""
    @State private var verification = ""
    @State private var error: String?
    @State private var stored = false

    private var profile: Profile? { model.book.accounts.first { $0.id == id && $0.source == nil } }

    private var submitTitle: String {
        stored ? "登录并替换" : "授权并保存"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            field("envelope", "账号邮箱") {
                TextField("OpenAI 登录邮箱", text: $email)
                    .disabled(profile?.email != nil || model.demo)
                    .accessibilityIdentifier("login.email")
            }
            field("lock", "账号密码") {
                SecureField(stored ? "输入新密码以替换" : "输入密码", text: $password)
                    .disabled(model.demo).accessibilityIdentifier("login.password")
            }
            field("shield", "2FA（可选）") {
                SecureField(id == nil ? "验证器设置密钥或当次 6 位码" : "验证器设置密钥", text: $verification)
                    .disabled(model.demo).accessibilityIdentifier("login.2fa")
            }
            if stored && verification.isEmpty {
                Text("替换时留空 2FA 将清除原密钥。").foregroundStyle(Color.muted)
            }
            if let error { Text(error).foregroundStyle(Color.danger) }
            HStack(spacing: 10) {
                if stored, let profile {
                    Pill("删除凭据", nil, .warning, large: true) { model.forgetWebLogin(profile) }
                }
                Spacer()
                Pill("取消", large: true) { model.back() }
                Pill(submitTitle, nil, .primary, large: true) {
                    submit()
                }.disabled(!model.demo && (email.isEmpty || password.isEmpty))
                    .accessibilityIdentifier("login.save")
            }.padding(.top, 4)
        }.font(.label(12)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        .onAppear {
            email = profile?.email ?? (model.demo ? "demo@example.com" : "")
            if let profile, !model.demo {
                do { stored = try WebLoginStore.contains(profile) }
                catch { self.error = "无法读取钥匙串状态，请解锁后重试。" }
            }
        }
        .onDisappear { password = ""; verification = "" }
    }

    private func field<Content: View>(_ icon: String, _ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 18).foregroundStyle(Color.muted)
            Text(label).frame(width: 77, alignment: .leading)
            content().textFieldStyle(.plain).accessibilityLabel(label)
        }.font(.label(13)).padding(.horizontal, 12).frame(height: 43)
            .background(Color.sidebar, in: RoundedRectangle(cornerRadius: 13))
    }

    private func submit() {
        guard model.busy == nil else { return }
        do {
            let login = try WebLogin(email: email, password: model.demo ? "demo" : password,
                                     verification: verification, allowTemporary: id == nil)
            try model.authorizeWebLogin(login, selected: id)
            password = ""
            verification = ""
        } catch WebLogin.Invalid.email { error = "请填写有效的登录邮箱。" }
        catch WebLogin.Invalid.password { error = "请检查密码长度和格式。" }
        catch WebLogin.Invalid.temporary { error = "6 位码无法用于后续登录，请填写验证器设置密钥。" }
        catch WebLogin.Invalid.verification { error = "请检查 2FA 设置密钥，仅支持 SHA1、6 位、30 秒的 TOTP。" }
        catch WebLogin.MatchError.ambiguous { error = "此邮箱对应多个工作区，请从目标账号的菜单中设置。" }
        catch WebLogin.MatchError.changed { error = "请核对当前账号的登录邮箱。" }
        catch { model.failure(error) }
    }
}
