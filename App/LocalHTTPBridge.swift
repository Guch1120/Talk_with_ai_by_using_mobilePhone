import Darwin
import Foundation

enum LocalNetworkInfo {
    /// Returns the device's current Wi-Fi IPv4 address (`en0`), or `nil` if unavailable.
    static func wifiIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var pointer: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: current.pointee.ifa_name)
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if name == "en0" {
                return ip
            }
            if fallback == nil && name.hasPrefix("en") {
                fallback = ip
            }
        }
        return fallback
    }
}

struct DialogueEventPayload: Codable, Sendable, Equatable {
    let turn: Int
    let timestamp: String
    let transcript: String
    let reply: String
    let emotion: String
    let webSearchUsed: Bool
    let webSearchQuery: String?

    enum CodingKeys: String, CodingKey {
        case turn, timestamp, transcript, reply, emotion
        case webSearchUsed = "web_search_used"
        case webSearchQuery = "web_search_query"
    }

    static func make(
        turn: Int,
        transcript: String,
        reply: String,
        emotion: SpeechEmotion = .neutral,
        outcome: WebSearchOutcome?
    ) -> DialogueEventPayload {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return DialogueEventPayload(
            turn: turn,
            timestamp: formatter.string(from: Date()),
            transcript: transcript,
            reply: reply,
            emotion: emotion.rawValue,
            webSearchUsed: outcome?.didSearch ?? false,
            webSearchQuery: outcome?.query
        )
    }

    func jsonLine() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

struct LocalHTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

enum LocalHTTPBridge {
    static func isHTTPPrefix(_ fourBytes: Data) -> Bool {
        guard fourBytes.count >= 4,
              let prefix = String(data: fourBytes.prefix(4), encoding: .ascii) else {
            return false
        }
        return prefix == "GET " || prefix == "POST" || prefix == "OPTI" || prefix == "HEAD"
    }

    static func parseRequest(_ rawData: Data) -> LocalHTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = rawData.range(of: separator) else { return nil }
        let headerText = String(decoding: rawData[..<headerRange.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        let body = Data(rawData[headerRange.upperBound...])
        return LocalHTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    static func makeResponse(
        status: String = "200 OK",
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) -> Data {
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type",
            "Connection: close"
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        var data = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }

    static func makeSSEHeader() -> Data {
        let lines = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream; charset=utf-8",
            "Cache-Control: no-cache",
            "Connection: keep-alive",
            "Access-Control-Allow-Origin: *"
        ]
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n: connected\n\n").utf8)
    }

    static func exportHistoryJSON(_ history: [ConversationTurn]) -> String {
        struct ExportItem: Codable {
            let turn: Int
            let transcript: String
            let reply: String
        }
        let items = history.enumerated().map { idx, turn in
            ExportItem(turn: idx + 1, transcript: turn.user, reply: turn.assistant)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(items),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    static func writeShareFile(named filename: String, content: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appending(path: filename)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// Standalone Python 3 client (standard library only) served at `/bridge.py` and via iOS Share Sheet.
    static let bridgePythonScript: String = #"""
#!/usr/bin/env python3
"""TalkWithAI PC Bridge (stdlib only) - Receive real-time JSON events from iPhone over USB or Wi-Fi.

Usage:
  1. USB (after running `iproxy 8765 8765`):
     python3 bridge.py --url http://127.0.0.1:8765
  2. Wi-Fi (same LAN):
     python3 bridge.py --url http://<iPhone-IP>:8765
  3. Save latest reply to JSON file & speak via local VOICEVOX Engine:
     python3 bridge.py --url http://127.0.0.1:8765 --json-file latest_reply.json --voicevox http://127.0.0.1:50021 --speaker 1
"""

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


def speak_voicevox(engine_url: str, speaker: int, text: str) -> None:
    q = urllib.parse.urlencode({"text": text, "speaker": speaker})
    req1 = urllib.request.Request(f"{engine_url.rstrip('/')}/audio_query?{q}", method="POST")
    query_json = urllib.request.urlopen(req1, timeout=15).read()
    req2 = urllib.request.Request(
        f"{engine_url.rstrip('/')}/synthesis?speaker={speaker}",
        data=query_json,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    wav = urllib.request.urlopen(req2, timeout=30).read()
    for player in (["aplay", "-q", "-t", "wav"], ["afplay", "/dev/stdin"]):
        try:
            subprocess.run(player, input=wav, check=False)
            return
        except FileNotFoundError:
            continue


def handle_event(args, payload: dict, ros_publishers=None) -> None:
    line = json.dumps(payload, ensure_ascii=False)
    print(line, flush=True)
    if args.json_file:
        target = Path(args.json_file)
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_suffix(target.suffix + ".tmp")
        tmp.write_text(line + "\n", encoding="utf-8")
        os.replace(tmp, target)
    if args.jsonl_file:
        target = Path(args.jsonl_file)
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("a", encoding="utf-8") as fp:
            fp.write(line + "\n")
    if ros_publishers is not None:
        msg_cls, pub_transcript, pub_reply = ros_publishers
        t_text = (payload.get("transcript") or "").strip()
        r_text = (payload.get("reply") or "").strip()
        if t_text:
            pub_transcript.publish(msg_cls(data=t_text))
        if r_text:
            pub_reply.publish(msg_cls(data=r_text))
    if args.voicevox:
        reply = (payload.get("reply") or "").strip()
        if reply:
            try:
                speak_voicevox(args.voicevox, args.speaker, reply)
            except Exception as exc:
                print(f"[VOICEVOX error] {exc}", file=sys.stderr, flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="TalkWithAI PC Bridge (SSE JSON receiver)")
    parser.add_argument("--url", default="http://127.0.0.1:8765", help="iPhone HTTP server URL")
    parser.add_argument("--json-file", default=None, help="Overwrite latest turn JSON to this path")
    parser.add_argument("--jsonl-file", default=None, help="Append every turn JSON line to this path")
    parser.add_argument("--voicevox", default=None, help="Optional VOICEVOX Engine URL (e.g. http://127.0.0.1:50021)")
    parser.add_argument("--speaker", type=int, default=1, help="VOICEVOX speaker ID (default: 1)")
    parser.add_argument("--ros2", action="store_true", help="Publish transcript/reply to ROS 2 topics via rclpy")
    parser.add_argument("--reply-topic", default="/talk_with_ai/reply", help="ROS 2 reply topic")
    parser.add_argument("--transcript-topic", default="/talk_with_ai/transcript", help="ROS 2 transcript topic")
    args = parser.parse_args()

    ros_publishers = None
    ros_node = None
    if args.ros2:
        import rclpy
        from std_msgs.msg import String as RosString
        rclpy.init()
        ros_node = rclpy.create_node("talk_with_ai_bridge")
        pub_t = ros_node.create_publisher(RosString, args.transcript_topic, 10)
        pub_r = ros_node.create_publisher(RosString, args.reply_topic, 10)
        ros_publishers = (RosString, pub_t, pub_r)
        print(f"ROS 2 publishing enabled: {args.transcript_topic}, {args.reply_topic}", file=sys.stderr, flush=True)

    events_url = f"{args.url.rstrip('/')}/events"
    print(f"Connecting to {events_url} ...", file=sys.stderr, flush=True)
    try:
        while True:
            try:
                with urllib.request.urlopen(events_url, timeout=None) as resp:
                    print("Connected. Waiting for conversation events...", file=sys.stderr, flush=True)
                    for raw in resp:
                        line = raw.decode("utf-8", errors="replace").strip()
                        if not line.startswith("data:"):
                            continue
                        body = line[5:].strip()
                        if not body:
                            continue
                        try:
                            payload = json.loads(body)
                        except json.JSONDecodeError:
                            continue
                        handle_event(args, payload, ros_publishers)
            except KeyboardInterrupt:
                return
            except Exception as exc:
                print(f"Disconnected ({exc}). Reconnecting in 2s...", file=sys.stderr, flush=True)
                time.sleep(2)
    finally:
        if ros_node is not None:
            import rclpy
            ros_node.destroy_node()
            rclpy.shutdown()


if __name__ == "__main__":
    main()
"""#

    /// Minimal, self-contained HTML/JS console served at `GET /` on port 8765.
    static func webUIHTML() -> String {
        #"""
<!doctype html>
<html lang="ja">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>TalkWithAI ローカルコンソール</title>
  <style>
    :root { color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", sans-serif; }
    body { max-width: 820px; margin: 0 auto; padding: 20px; line-height: 1.5; }
    h1 { font-size: 1.35rem; margin-bottom: 6px; }
    .meta { font-size: 0.85rem; opacity: 0.75; margin-bottom: 16px; }
    .card { border: 1px solid rgba(128,128,128,.3); border-radius: 12px; padding: 14px; margin-bottom: 14px; }
    .row { display: flex; gap: 8px; flex-wrap: wrap; align-items: center; }
    input[type=text] { flex: 1; min-width: 220px; padding: 10px; border-radius: 8px; border: 1px solid rgba(128,128,128,.4); }
    button, a.btn { padding: 9px 14px; border-radius: 8px; border: none; background: #0a84ff; color: #fff; font-weight: 600; cursor: pointer; text-decoration: none; font-size: 0.9rem; }
    button.sec, a.btn.sec { background: rgba(128,128,128,.2); color: inherit; }
    pre { background: rgba(128,128,128,.12); padding: 10px; border-radius: 8px; overflow-x: auto; font-size: 0.85rem; }
    .turn { border-bottom: 1px solid rgba(128,128,128,.2); padding: 8px 0; }
    .turn:last-child { border-bottom: none; }
    .badge { display: inline-block; font-size: 0.75rem; padding: 2px 8px; border-radius: 999px; background: rgba(10,132,255,.15); color: #0a84ff; }
  </style>
</head>
<body>
  <h1>TalkWithAI PC連携コンソール</h1>
  <div class="meta">接続状態: <span id="status" class="badge">接続中...</span></div>

  <div class="card">
    <div class="row">
      <input id="msg" type="text" placeholder="iPhoneのLLMへテキスト送信（Enterで送信）..." />
      <button id="sendBtn">送信</button>
    </div>
  </div>

  <div class="card">
    <div class="row" style="justify-content:space-between; margin-bottom:8px;">
      <strong>リアルタイムJSONイベント（/events）</strong>
      <div class="row">
        <a class="btn sec" href="/latest.json" target="_blank">latest.json</a>
        <a class="btn sec" href="/history.json" download="talkwithai_history.json">履歴JSON保存</a>
        <a class="btn sec" href="/bridge.py" download="bridge.py">bridge.py取得</a>
      </div>
    </div>
    <div id="log"><em>会話が発生するとここにリアルタイム表示されます。</em></div>
  </div>

  <div class="card">
    <strong>PC側コマンド連携（リポジトリ不要）</strong>
    <pre id="cmds"></pre>
  </div>

  <script>
    const origin = location.origin;
    document.getElementById('cmds').textContent =
      `# リアルタイムJSON購読 (SSE)\ncurl -N ${origin}/events\n\n` +
      `# 最新ターンJSON取得\ncurl ${origin}/latest.json\n\n` +
      `# 単体Pythonブリッジを取得してVOICEVOX/ファイル保存\ncurl -O ${origin}/bridge.py\npython3 bridge.py --url ${origin} --json-file latest_reply.json`;

    const logEl = document.getElementById('log');
    const statusEl = document.getElementById('status');
    let hasItems = false;

    function appendEvent(ev) {
      if (!hasItems) { logEl.innerHTML = ''; hasItems = true; }
      const div = document.createElement('div');
      div.className = 'turn';
      div.innerHTML =
        `<div><strong>あなた:</strong> ${escapeHtml(ev.transcript || '')}</div>` +
        `<div><strong>AI:</strong> ${escapeHtml(ev.reply || '')}</div>` +
        `<pre>${escapeHtml(JSON.stringify(ev))}</pre>`;
      logEl.prepend(div);
    }
    function escapeHtml(s) {
      return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }

    fetch('/history.json').then(r => r.json()).then(list => {
      if (Array.isArray(list)) list.forEach(appendEvent);
    }).catch(() => {});

    const es = new EventSource('/events');
    es.onopen = () => { statusEl.textContent = 'SSE接続中'; };
    es.onerror = () => { statusEl.textContent = '再接続待ち...'; };
    es.onmessage = (e) => {
      try { appendEvent(JSON.parse(e.data)); } catch {}
    };

    async function sendChat() {
      const input = document.getElementById('msg');
      const text = input.value.trim();
      if (!text) return;
      input.value = '';
      statusEl.textContent = 'LLM応答生成中...';
      try {
        const res = await fetch('/api/chat', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ text })
        });
        if (!res.ok) throw new Error(await res.text());
        statusEl.textContent = 'SSE接続中';
      } catch (err) {
        statusEl.textContent = 'エラー: ' + err.message;
      }
    }
    document.getElementById('sendBtn').onclick = sendChat;
    document.getElementById('msg').addEventListener('keydown', e => { if (e.key === 'Enter') sendChat(); });
  </script>
</body>
</html>
"""#
    }
}
