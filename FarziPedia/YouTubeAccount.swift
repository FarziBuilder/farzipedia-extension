import SwiftUI
import WebKit

/// Optional YouTube sign-in. Renders load YouTube in a WKWebView that uses the app's
/// default (persistent) website data store, so signing in once here carries over to
/// every render. A YouTube Premium account then plays without ads, which keeps capture
/// quick. Google's own page handles the sign-in; FarziPedia never sees the password.
@MainActor
final class YouTubeAccount: ObservableObject {
    static let shared = YouTubeAccount()
    @Published private(set) var signedIn = false

    static let signInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fm.youtube.com%2F")!

    /// Signed in when YouTube's session cookies are present.
    func refresh() async {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        signedIn = cookies.contains { cookie in
            cookie.domain.hasSuffix("youtube.com") && ["SAPISID", "__Secure-3PAPISID", "LOGIN_INFO"].contains(cookie.name)
        }
    }

    /// Forget the YouTube/Google session in the app's browser view (nothing else is stored).
    func signOut() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let google = records.filter { record in
            ["youtube", "google", "ytimg", "googlevideo", "gstatic"].contains { record.displayName.contains($0) }
        }
        await store.removeData(ofTypes: types, for: google)
        await refresh()
    }
}

/// Google's sign-in page in the same kind of web view the renders use.
struct YouTubeSignInView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var account = YouTubeAccount.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Sign in with Google so YouTube knows thee. With YouTube Premium, videos play without ads while FarziPedia works. Google handles the sign-in; FarziPedia never sees thy password.")
                    .font(Theme.serif(14))
                    .foregroundStyle(Theme.inkSoft)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(Theme.parchmentLight)
                SignInWebView(url: YouTubeAccount.signInURL)
                    .ignoresSafeArea(edges: .bottom)
            }
            .navigationTitle("Sign in to YouTube")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        Task {
                            await account.refresh()
                            dismiss()
                        }
                    }
                }
            }
            // Close by itself once Google has signed the user in to YouTube.
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await account.refresh()
                    if account.signedIn { dismiss(); break }
                }
            }
        }
    }
}

private struct SignInWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        // Default configuration = default data store, shared with RenderJob's web view.
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.customUserAgent = RenderJob.userAgent
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
