import Foundation
import Network
import Security
import SkyfallSession

/// Loopback-only HTTP server (127.0.0.1:8765) for authenticated remote human
/// approval of pending Skyfall confirmations (fronted by `tailscale serve`).
final class RemoteApprovalServer: @unchecked Sendable {
    private let session: SkyfallSession
    private let port: UInt16
    private let token: String
    private let queue = DispatchQueue(label: "skyfall.remote-approval")
    private var listener: NWListener?
    private let lock = NSLock()
    private var lastNotifiedKey: String?

    init(session: SkyfallSession, port: UInt16 = 8765) {
        self.session = session
        self.port = port
        self.token = Self.loadOrCreateToken()
    }

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: port)!
        )
        do {
            let newListener = try NWListener(using: params)
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            newListener.start(queue: queue)
            listener = newListener
        } catch {
            fputs("RemoteApprovalServer failed to bind 127.0.0.1:\(port): \(error)\n", stderr)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func clearLastNotification() {
        lock.lock()
        lastNotifiedKey = nil
        lock.unlock()
    }

    func notifyPendingIfNeeded(snapshot: SessionSnapshot) {
        guard snapshot.confirming else { return }
        let summary = snapshot.confirmDetails?.summary
            ?? snapshot.permission?.question
            ?? snapshot.proposedAction?.label
            ?? "Pending Skyfall action"
        let app = snapshot.permission?.name ?? snapshot.confirmDetails?.app ?? snapshot.target?.appName ?? "macOS"
        let key = "\(snapshot.request?.id ?? "")|\(app)|\(summary)"

        lock.lock()
        if lastNotifiedKey == key {
            lock.unlock()
            return
        }
        lastNotifiedKey = key
        lock.unlock()

        guard let cfg = Self.loadSlackNotifyConfig() else { return }
        let approveURL = "\(cfg.publicBaseUrl)/?token=\(token)"
        let who = snapshot.requestedBy.map { " (\($0))" } ?? ""
        let text = "⚠️ *Skyfall needs approval*\(who)\n• *App:* \(app)\n• *Action:* \(summary)\n👉 <\(approveURL)|Open Approval Card>"
        Self.postSlackMessage(botToken: cfg.botToken, channel: cfg.channel, text: text)
    }

    // MARK: - HTTP Handling

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let raw = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let response = self.route(raw)
            conn.send(content: response, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    private func route(_ raw: String) -> Data {
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return httpResponse(status: "400 Bad Request", contentType: "text/plain", body: "Bad request")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return httpResponse(status: "400 Bad Request", contentType: "text/plain", body: "Bad request")
        }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let comps = URLComponents(string: "http://127.0.0.1\(target)")
        let path = comps?.path ?? "/"
        let queryItems = comps?.queryItems ?? []
        let queryToken = queryItems.first(where: { $0.name == "token" })?.value
        let bearerToken: String? = headers["authorization"].flatMap { auth in
            auth.lowercased().hasPrefix("bearer ") ? String(auth.dropFirst(7)) : nil
        }

        guard queryToken == token || bearerToken == token else {
            return httpResponse(
                status: "401 Unauthorized",
                contentType: "application/json",
                body: #"{"error":"unauthorized"}"#
            )
        }

        switch (method, path) {
        case ("GET", "/"):
            return httpResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: htmlPage(token: token))
        case ("GET", "/api/status"):
            return httpResponse(status: "200 OK", contentType: "application/json", body: statusJSON())
        case ("POST", "/api/approve"):
            let always = queryItems.first(where: { $0.name == "always" })?.value == "1"
            let ok = session.confirmPendingRequestRemotely(allowAppAlways: always)
            return httpResponse(status: "200 OK", contentType: "application/json", body: #"{"ok":\#(ok)}"#)
        case ("POST", "/api/reject"):
            let ok = session.rejectPendingRequestRemotely()
            return httpResponse(status: "200 OK", contentType: "application/json", body: #"{"ok":\#(ok)}"#)
        case ("POST", "/api/stop"):
            session.globalStop()
            return httpResponse(status: "200 OK", contentType: "application/json", body: #"{"ok":true}"#)
        default:
            return httpResponse(status: "404 Not Found", contentType: "application/json", body: #"{"error":"not_found"}"#)
        }
    }

    private func statusJSON() -> String {
        let s = session.snapshot
        let dict: [String: Any] = [
            "confirming": s.confirming,
            "isPermission": s.permission != nil,
            "canAllowAlways": s.permission?.bundleId != nil,
            "app": s.permission?.name ?? s.confirmDetails?.app ?? s.target?.appName ?? "",
            "action": s.confirmDetails?.action ?? "",
            "target": s.confirmDetails?.target ?? "",
            "summary": s.confirmDetails?.summary ?? s.permission?.question ?? s.proposedAction?.label ?? "",
            "requestedBy": s.requestedBy ?? "",
            "statusText": s.statusText ?? "",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    private func httpResponse(status: String, contentType: String, body: String) -> Data {
        let bodyData = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(bodyData)
        return out
    }

    private func htmlPage(token: String) -> String {
        let safeToken = token.replacingOccurrences(of: "\"", with: "")
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <title>Skyfall Approvals</title>
        <style>
          body{margin:0;background:#0b1113;color:#edf2f4;font-family:-apple-system,BlinkMacSystemFont,sans-serif;padding:20px;display:flex;justify-content:center}
          .card{width:100%;max-width:440px;background:#141e22;border:1px solid #24363c;border-radius:18px;padding:22px;box-shadow:0 10px 30px rgba(0,0,0,.35)}
          h1{margin:0 0 6px;font-size:20px;letter-spacing:-.2px}
          .sub{color:#8fa6ae;font-size:13px;margin-bottom:18px}
          .pill{display:inline-block;padding:4px 10px;border-radius:999px;font-size:12px;font-weight:600;margin-bottom:14px}
          .pill.idle{background:#1b2c32;color:#8fa6ae}
          .pill.pending{background:#3b2b0d;color:#f5b942}
          .box{background:#0e1619;border:1px solid #203137;border-radius:12px;padding:14px;margin-bottom:18px;min-height:68px}
          .label{font-size:11px;text-transform:uppercase;letter-spacing:.06em;color:#7d959d;margin-bottom:4px}
          .val{font-size:16px;font-weight:600;line-height:1.35;word-break:break-word}
          .btns{display:flex;flex-direction:column;gap:10px}
          button{border:0;border-radius:12px;padding:15px 16px;font-size:16px;font-weight:600;cursor:pointer;-webkit-tap-highlight-color:transparent}
          button:disabled{opacity:.35;cursor:default}
          .approve{background:#16a34a;color:#fff}
          .always{background:#0f766e;color:#fff}
          .reject{background:#dc2626;color:#fff}
          .stop{background:#253338;color:#cbd5e1;font-size:14px;padding:11px}
          #msg{margin-top:12px;font-size:13px;color:#8fa6ae;min-height:18px;text-align:center}
        </style>
        </head>
        <body>
        <div class="card">
          <h1>Skyfall Remote Approval</h1>
          <div class="sub">Mac mini · Tailscale private control</div>
          <div id="pill" class="pill idle">Idle</div>
          <div class="box">
            <div class="label" id="app">No pending confirmation</div>
            <div class="val" id="summary">Waiting for Skyfall to request permission…</div>
          </div>
          <div class="btns">
            <button id="btnApprove" class="approve" disabled onclick="act('/api/approve')">Approve Once</button>
            <button id="btnAlways" class="always" style="display:none" onclick="act('/api/approve?always=1')">Always Allow App</button>
            <button id="btnReject" class="reject" disabled onclick="act('/api/reject')">Reject</button>
            <button class="stop" onclick="act('/api/stop')">Emergency Stop</button>
          </div>
          <div id="msg"></div>
        </div>
        <script>
        const TOKEN = "\(safeToken)";
        const hdrs = { Authorization: "Bearer " + TOKEN };
        async function poll() {
          try {
            const r = await fetch("/api/status", { headers: hdrs });
            const d = await r.json();
            const pill = document.getElementById("pill");
            const app = document.getElementById("app");
            const sum = document.getElementById("summary");
            const bA = document.getElementById("btnApprove");
            const bW = document.getElementById("btnAlways");
            const bR = document.getElementById("btnReject");
            if (d.confirming) {
              pill.className = "pill pending";
              pill.textContent = d.requestedBy ? ("Pending · " + d.requestedBy) : "Pending Confirmation";
              app.textContent = d.app || "macOS";
              sum.textContent = d.summary || (d.action + " " + d.target);
              bA.disabled = false;
              bR.disabled = false;
              bW.style.display = d.canAllowAlways ? "block" : "none";
            } else {
              pill.className = "pill idle";
              pill.textContent = "Idle";
              app.textContent = "No pending confirmation";
              sum.textContent = d.statusText || "Waiting for Skyfall to request permission…";
              bA.disabled = true;
              bR.disabled = true;
              bW.style.display = "none";
            }
          } catch (e) {}
        }
        async function act(url) {
          document.getElementById("msg").textContent = "Sending…";
          try {
            const r = await fetch(url, { method: "POST", headers: hdrs });
            const d = await r.json();
            document.getElementById("msg").textContent = d.ok ? "Done ✓" : "Nothing pending";
            poll();
          } catch (e) {
            document.getElementById("msg").textContent = "Request failed";
          }
        }
        poll();
        setInterval(poll, 1200);
        </script>
        </body>
        </html>
        """
    }

    // MARK: - Token & Slack Notification Config

    private static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Skyfall", isDirectory: true)
    }

    private static func loadOrCreateToken() -> String {
        let dir = supportDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("remote-approval.token")
        if let existing = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let generated = bytes.map { String(format: "%02x", $0) }.joined()
        try? generated.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return generated
    }

    private struct SlackNotifyConfig: Decodable {
        let botToken: String
        let channel: String
        let publicBaseUrl: String
    }

    private static func loadSlackNotifyConfig() -> SlackNotifyConfig? {
        let url = supportDir.appendingPathComponent("slack-notify.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SlackNotifyConfig.self, from: data)
    }

    private static func postSlackMessage(botToken: String, channel: String, text: String) {
        guard let url = URL(string: "https://slack.com/api/chat.postMessage") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(botToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = ["channel": channel, "text": text]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req).resume()
    }
}
