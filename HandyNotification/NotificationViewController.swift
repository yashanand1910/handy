import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// Long-press a Handy notification: the chat so far (scrollable), and replies typed in the
/// notification appear in it as they're sent, like Messages.
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private let model = PreviewModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        // Plain UIKit under the SwiftUI chat: if only this shows, the extension runs but
        // SwiftUI doesn't draw; if nothing shows, the extension isn't running at all.
        let probe = UILabel()
        probe.text = "Loading the chat…"
        probe.font = .preferredFont(forTextStyle: .footnote)
        probe.textColor = .secondaryLabel
        probe.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(probe)
        NSLayoutConstraint.activate([
            probe.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            probe.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
        let host = UIHostingController(rootView: PreviewView(model: model))
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
        preferredContentSize = CGSize(width: view.bounds.width, height: 460)
    }

    func didReceive(_ notification: UNNotification) {
        let info = notification.request.content.userInfo
        model.load(url: info["url"] as? String, session: info["session"] as? String,
                   title: notification.request.content.title, body: notification.request.content.body)
    }

    /// The Reply action: send it here and keep the preview open, showing it arrive.
    func didReceive(_ response: UNNotificationResponse, completionHandler: @escaping (UNNotificationContentExtensionResponseOption) -> Void) {
        guard let reply = response as? UNTextInputNotificationResponse else {
            completionHandler(.dismissAndForwardAction)
            return
        }
        model.send(reply.userText)
        completionHandler(.doNotDismiss)
    }
}

@MainActor @Observable
final class PreviewModel {
    var title = ""
    var messages: [Message] = []
    var sending: [String] = []
    var error: String?
    private var api: API?
    private var session: String?

    func load(url: String?, session: String?, title: String, body: String) {
        self.title = title
        // Something to read at once, while the chat loads
        if messages.isEmpty, !body.isEmpty { messages = [Message(id: "body", role: "assistant", text: body)] }
        guard let url, let session else { error = "This notification has no session"; return }
        api = API(url: url)
        self.session = session
        Task { await refresh() }
    }

    func refresh() async {
        guard let api, let session else { return }
        do {
            // Few and plain: extensions get little memory, and running out shows a blank grey box
            messages = Array(try await api.messages(session).filter { $0.role != "tool" }.suffix(12))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func send(_ text: String) {
        guard let api, let session else { return }
        sending.append(text)
        Task {
            do {
                _ = try await api.send(session, text)
                // Watch for the reply landing (and Claude's answer starting) for a while.
                for _ in 0..<20 {
                    try? await Task.sleep(for: .seconds(1.5))
                    await refresh()
                    if messages.contains(where: { $0.role == "user" && $0.text == text }) { sending.removeAll { $0 == text } }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct PreviewView: View {
    let model: PreviewModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(model.messages) { m in
                        if m.role == "user" {
                            HStack {
                                Spacer(minLength: 40)
                                Text(inlineMarkdown(m.text))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            }
                        } else {
                            Text(inlineMarkdown(m.text)).font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    ForEach(model.sending, id: \.self) { t in
                        HStack {
                            Spacer(minLength: 40)
                            Text(t).foregroundStyle(.white).opacity(0.7)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Color.accentColor.gradient.opacity(0.7), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                    if let e = model.error { Text(e).font(.caption).foregroundStyle(.secondary) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding()
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: model.messages.count + model.sending.count) { withAnimation { proxy.scrollTo("end") } }
            .overlay { if model.messages.isEmpty && model.error == nil { ProgressView() } }
        }
    }
}
