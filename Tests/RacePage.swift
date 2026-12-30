import AppKit
import WebKit

/// The neutral page of the head-to-head race (`Tests/HeadToHead.mjs`): every app gets the same page and only the page says what happened to it.
/// Reads a command a line on stdin: `show {"task":…,"seed":…}`, `front` (is it in front?), `solve MS` (stands in
/// for an app, to check the timer) and `quit`.
/// Prints a JSON line for the page being ready, the first input it felt, the goal being reached and the goal being lost again.
@main @MainActor final class RacePage: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private let window = NSWindow(contentRect: NSScreen.main?.visibleFrame ?? .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private var web: WKWebView?
    private var shown = "{}"

    static func main() {
        let app = NSApplication.shared, page = RacePage()
        app.setActivationPolicy(.regular)
        app.delegate = page
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "race")
        let view = WKWebView(frame: window.contentLayoutRect, configuration: config)
        view.navigationDelegate = self
        view.autoresizingMask = [.width, .height]
        window.title = "Marsh Street Market"
        window.contentView = view
        if let frame = NSScreen.main?.visibleFrame { window.setFrame(frame, display: true) }
        window.makeKeyAndOrderFront(nil)
        web = view
        Task {
            do { for try await line in FileHandle.standardInput.bytes.lines { obey(line) } } catch { tell(["kind": "unread", "error": "\(error)"]) }
            NSApp.terminate(nil)
        }
        tell(["kind": "open", "pid": getpid()])
    }

    // System alerts can sit over the web view even with the page still key. Don't let the competitors click one.
    private var coveredByAlert: Bool {
        let alerts = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.UserNotificationCenter").map(\.processIdentifier))
        guard !alerts.isEmpty else { return false }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return true }
        return windows.contains { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t, alerts.contains(pid) else { return false }
            return (row[kCGWindowAlpha as String] as? Double ?? 1) > 0
        }
    }

    private func obey(_ line: String) {
        let words = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch words.first {
        case "show":
            shown = words.last ?? "{}"
            window.makeKeyAndOrderFront(nil)
            web?.loadHTMLString(racePage, baseURL: nil)
        case "front": tell(["kind": "front", "front": NSApp.isActive && window.isKeyWindow && !coveredByAlert])
        case "solve": web?.evaluateJavaScript("solve(\(Int(words.last ?? "") ?? 0))", completionHandler: nil)
        case "quit": NSApp.terminate(nil)
        default: tell(["kind": "unknown", "line": line])
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        webView.evaluateJavaScript("arm(\(shown))") { _, error in
            MainActor.assumeIsolated {
                self.window.makeFirstResponder(webView)
                self.tell(["kind": "ready", "error": error.map { "\($0)" } ?? ""])
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] { tell(body) }
    }

    private func tell(_ body: [String: Any]) {
        let line = body.merging(["at": Date().timeIntervalSince1970 * 1000]) { $1 }
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: .sortedKeys) else { return }
        FileHandle.standardOutput.write(data + Data([0x0A]))
    }
}

private let racePage = """
<!doctype html><html lang="en"><meta charset="utf-8"><title>Marsh Street Market</title>
<style>
body{font:16px -apple-system;margin:0;color:#1d1d1f;background:#fff}
header{padding:16px 32px;border-bottom:1px solid #ccc;display:flex;gap:24px;align-items:center}
main{display:grid;grid-template-columns:1fr 1fr;gap:20px 48px;padding:20px 32px;max-width:1500px}
section{border:1px solid #ccc;border-radius:8px;padding:12px 20px}
h1{font-size:20px;margin:0}h2{font-size:17px;margin:4px 0 10px}
button,input,textarea{font:inherit;padding:6px 12px}
nav button[aria-selected=true]{background:#0a58ca;color:#fff}
.row{display:flex;justify-content:space-between;align-items:center;padding:6px 0}
#feed{padding:0 32px}#feed p{padding:22px 0;border-top:1px solid #ddd;margin:0}
</style>
<header><h1>Marsh Street Market</h1><nav role="tablist" id="tabs"></nav>
<form id="find"><input id="query" aria-label="Search" placeholder="Search"> <button>Search</button></form></header>
<main>
<section><h2>Products</h2><div id="products"></div></section>
<section><h2>Notifications</h2><div id="switches"></div></section>
<section><h2>Meal</h2><div id="meals"></div></section>
<section><h2>Message to the shop</h2><textarea id="message" aria-label="Message" rows="3" cols="50"></textarea></section>
<section><h2>Book a visit</h2><form id="visit"><div class="row"><label for="name">Name</label><input id="name"></div>
<div id="days"></div><button>Save</button></form></section>
<section><h2>Status</h2><p id="status">Nothing yet</p></section>
</main><div id="feed"></div>
<script>
let state, goal, felt = true, won = false, armed = false, seed = 1, task = '';
const $ = id => document.getElementById(id), tell = body => webkit.messageHandlers.race.postMessage(body);
const plain = text => text.trim().toLowerCase().replace(/[.!]+$/, '');
const fresh = () => ({tab: '', email: false, sms: false, digest: false, cart: [], query: '', message: '', meal: '', saved: '', scrolled: false});
const goals = {
  scroll: {scrolled: true}, tab: {tab: 'Deliveries'}, toggle: {email: true}, type: {message: 'see you on thursday at two'},
  pick: {cart: ['green kettle']}, search: {query: 'climbing'}, choose: {meal: 'vegetarian'}, form: {saved: 'marta ruiz, friday'}
};
function mix(list) {
  const out = list.slice();
  for (let i = out.length - 1; i > 0; i--) { seed = (seed * 48271) % 2147483647; const j = seed % (i + 1); [out[i], out[j]] = [out[j], out[i]]; }
  return out;
}
function changed() {
  $('status').textContent = state.saved ? 'Saved: ' + state.saved : state.query ? 'Results for ' + state.query : state.cart.length ? 'In the cart: ' + state.cart.join(', ') : 'Nothing yet';
  const now = JSON.stringify({...state, scrolled: goal.scrolled ? state.scrolled : false}) === JSON.stringify(goal);
  if (armed && now !== won) { won = now; tell({kind: now ? 'goal' : 'lost'}); }
}
function arm(options) {
  seed = (options.seed || 1) + 1; task = options.task; state = fresh(); goal = {...fresh(), ...goals[task]};
  const tabs = mix(['Orders', 'Deliveries', 'Returns', 'Account']), box = (type, group, name, label) =>
    `<div class="row"><label for="${name}">${label}</label><input type="${type}" name="${group}" id="${name}" value="${label}"></div>`;
  $('tabs').innerHTML = tabs.map(t => `<button role="tab" aria-selected="false">${t}</button>`).join(' ');
  $('products').innerHTML = mix(['green kettle', 'red kettle', 'green teapot', 'blue kettle']).map(p =>
    `<div class="row"><span>${p[0].toUpperCase() + p.slice(1)}</span><button data-item="${p}">Add to cart</button></div>`).join('');
  $('switches').innerHTML = mix([['email', 'Email notifications'], ['sms', 'SMS notifications'], ['digest', 'Weekly digest']]).map(s => box('checkbox', 'switch', ...s)).join('');
  $('meals').innerHTML = mix(['Vegetarian', 'Chicken', 'Fish']).map(m => box('radio', 'meal', m.toLowerCase(), m)).join('');
  $('days').innerHTML = ['Wednesday', 'Thursday', 'Friday'].map(d => box('radio', 'day', d.toLowerCase(), d)).join('');
  $('feed').innerHTML = Array.from({length: 60}, (_, i) => `<p>Note ${i + 1} from the market: stall ${(i * 7) % 40 + 1} opens at nine.</p>`).join('');
  document.querySelectorAll('#tabs button').forEach(b => b.onclick = () => {
    document.querySelectorAll('#tabs button').forEach(o => o.setAttribute('aria-selected', o === b)); state.tab = b.textContent; changed();
  });
  document.querySelectorAll('[data-item]').forEach(b => b.onclick = () => { state.cart.push(b.dataset.item); changed(); });
  document.querySelectorAll('[name=switch]').forEach(b => b.onchange = () => { state[b.id] = b.checked; changed(); });
  document.querySelectorAll('[name=meal]').forEach(b => b.onchange = () => { state.meal = b.id; changed(); });
  $('message').oninput = () => { state.message = plain($('message').value); changed(); };
  $('find').onsubmit = e => { e.preventDefault(); state.query = plain($('query').value); changed(); };
  $('visit').onsubmit = e => {
    e.preventDefault(); const day = document.querySelector('[name=day]:checked');
    state.saved = plain($('name').value) + ', ' + (day ? day.id : 'no day'); changed();
  };
  scrollTo(0, 0);
  setTimeout(() => { felt = false; armed = true; tell({kind: 'armed'}); }, 150);
}
for (const type of ['pointerdown', 'mousedown', 'click', 'keydown', 'input', 'change', 'scroll'])
  addEventListener(type, () => {
    if (!armed) return;
    if (!felt) { felt = true; tell({kind: 'first', type}); }
    if (type === 'scroll' && state.scrolled !== (scrollY > 150)) { state.scrolled = scrollY > 150; changed(); }
  }, true);
function solve(wait) {
  const press = target => target.click(), fill = (id, text) => { $(id).value = text; $(id).dispatchEvent(new Event('input', {bubbles: true})); };
  setTimeout(() => ({
    scroll: () => scrollTo(0, 600), tab: () => press([...document.querySelectorAll('#tabs button')].find(b => b.textContent === 'Deliveries')),
    toggle: () => press($('email')), type: () => fill('message', 'See you on Thursday at two.'), pick: () => press(document.querySelector('[data-item="green kettle"]')),
    search: () => { fill('query', 'climbing'); press(document.querySelector('#find button')); }, choose: () => press($('vegetarian')),
    form: () => { fill('name', 'Marta Ruiz'); press($('friday')); press(document.querySelector('#visit button')); }
  })[task](), wait);
}
</script></html>
"""
