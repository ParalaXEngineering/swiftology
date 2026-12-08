import SprotoKit
import ParalaXSwiftUI
import SwiftUI

/// Host, user, password, OTP on demand, then the certificate fingerprint to trust (first use or changed).
struct LoginView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var host = ""
    @State private var user = ""
    @State private var password = ""
    @State private var otp = ""
    @State private var showOTP = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if case .acceptCertificate(let fp, let previous) = model.loginState {
                certificate(fp, previous: previous)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            model.resetLogin()
            if host.isEmpty { (host, user) = (model.session?.host ?? "", model.session?.user ?? "") }
        }
        .onChange(of: model.loginState) { _, state in
            if state == .otpRequired { showOTP = true }
            if state == .done { dismissWindow(id: "login") }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connexion au NAS").font(.title3.weight(.semibold))
            Form {
                TextField("NAS", text: $host, prompt: Text("nas.local"))
                TextField("Utilisateur", text: $user)
                SecureField("Mot de passe", text: $password)
                if showOTP {
                    TextField("Code de vérification", text: $otp, prompt: Text("123456"))
                }
            }
            switch model.loginState {
            case .connecting:
                ProgressView().controlSize(.small)
            case .otpRequired:
                Text("Saisissez le code de votre application d’authentification.").font(.callout)
            case .failed(let message, let code):
                VStack(alignment: .leading, spacing: 2) {
                    Text(message).foregroundStyle(.red)
                    if let code { Text(code).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            default:
                EmptyView()
            }
            HStack {
                Spacer()
                Button("Annuler") { dismissWindow(id: "login") }.keyboardShortcut(.cancelAction)
                Button("Se connecter") {
                    Task { await model.login(host: host, user: user, password: password, otp: showOTP ? otp : nil) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(host.isEmpty || user.isEmpty || password.isEmpty || model.loginState == .connecting
                    || (showOTP && otp.isEmpty))
            }
        }
    }

    private func certificate(_ fp: String, previous: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let previous {
                Label("Le certificat de \(host) a changé", systemImage: "exclamationmark.triangle.fill")
                    .font(.title3.weight(.semibold)).foregroundStyle(ParalaXTheme.warning)
                Text("Ancienne empreinte : \(fingerprintPairs(previous))").font(.caption.monospaced()).foregroundStyle(.secondary)
            } else {
                Text("Première connexion à \(host)").font(.title3.weight(.semibold))
            }
            Text("Empreinte SHA-256 du certificat :")
            Text(fingerprintPairs(fp)).font(.body.monospaced()).textSelection(.enabled)
            Text("Comparez-la avec celle du certificat du NAS (DSM › Sécurité › Certificat). Swiftology refusera ensuite tout autre certificat.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Annuler") { model.resetLogin() }.keyboardShortcut(.cancelAction)
                Button("Faire confiance") { Task { await model.acceptCertificate() } }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
