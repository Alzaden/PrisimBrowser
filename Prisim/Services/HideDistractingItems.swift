import SwiftUI
import WebKit

/// Safari-style **Hide Distracting Items** (page menu → Page Tools). While it's on, a tap on the page highlights the
/// element under the finger (tap it again to grow the selection to its container) and a floating **Hide** button
/// dissolves it (fade + blur, then `display: none`). The native bar offers **Undo** and **Done**.
///
/// Session-only by design: nothing is saved. Elements are hidden with inline styles on the current document, so a
/// reload or navigation shows them again (`BrowserTab` resets its state when a new document commits).
///
/// The picker runs in Prisim's isolated helper world (`PrisimContentWorld.helpers`, state under `window.__prisim.hide`),
/// so the page can't see or tamper with it; it only shares the DOM.
@MainActor
enum HideDistractingItems {
    static var world: WKContentWorld { PrisimContentWorld.helpers }
    static let handlerName = "prisimHideDistractions"
    private static let handler = Handler()

    /// Turns the picker on for the tab's current page.
    static func start(on tab: BrowserTab) {
        guard let webView = tab.liveWebView, let scheme = webView.url?.scheme?.lowercased(),
              scheme == "https" || scheme == "http" || scheme == "file" else { return }
        let controller = webView.configuration.userContentController
        // Re-registering is safe (and needed after a configuration reset); adding a name twice would throw.
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: world)
        controller.add(handler, contentWorld: world, name: handlerName)
        webView.evaluateJavaScript(script, in: nil, in: world) { result in
            Task { @MainActor in
                if case .success(let value) = result, let count = (value as? NSNumber)?.intValue {
                    tab.hiddenDistractionCount = count
                }
            }
        }
        tab.isHidingDistractions = true
    }

    /// Brings back the most recently hidden element.
    static func undo(on tab: BrowserTab) {
        tab.liveWebView?.evaluateJavaScript("(window.__prisim && window.__prisim.hide) ? window.__prisim.hide.undo() : 0",
                                            in: nil, in: world) { result in
            Task { @MainActor in
                if case .success(let value) = result, let count = (value as? NSNumber)?.intValue {
                    tab.hiddenDistractionCount = count
                }
            }
        }
    }

    /// Leaves picking mode; hidden elements stay hidden until the page reloads.
    static func finish(on tab: BrowserTab) {
        tab.isHidingDistractions = false
        tab.liveWebView?.evaluateJavaScript("window.__prisim && window.__prisim.hide && window.__prisim.hide.stop(); 0",
                                            in: nil, in: world, completionHandler: nil)
    }

    /// Page → app: the number of elements hidden so far.
    final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard message.frameInfo.isMainFrame,
                      message.world == HideDistractingItems.world,
                      let tab = message.webView?.navigationDelegate as? BrowserTab,
                      let body = message.body as? [String: Any],
                      let count = (body["count"] as? NSNumber)?.intValue else { return }
                if tab.hiddenDistractionCount != count { tab.hiddenDistractionCount = count }
            }
        }
    }

    /// Installs (once per document) and starts the picker; returns the number of elements already hidden.
    static let script = #"""
    (function () {
      var P = window.__prisim = window.__prisim || {};
      if (P.hide) { P.hide.start(); return P.hide.count(); }
      var stack = [];
      var active = false, selected = null, host = null, root = null, box = null, btn = null, style = null, raf = 0;

      function post() {
        try { webkit.messageHandlers.prisimHideDistractions.postMessage({ count: stack.length }); } catch (e) {}
      }

      function build() {
        host = document.createElement('prisim-hide-ui');
        host.style.cssText = 'all:initial;position:fixed;left:0;top:0;width:0;height:0;z-index:2147483647;pointer-events:none;';
        root = host.attachShadow({ mode: 'closed' });
        root.innerHTML =
          '<style>' +
          '.box{position:fixed;display:none;box-sizing:border-box;border:2.5px solid #0a84ff;border-radius:10px;' +
          'background:rgba(10,132,255,.16);box-shadow:0 0 0 100vmax rgba(0,0,0,.28);pointer-events:none;' +
          'transition:left .18s ease,top .18s ease,width .18s ease,height .18s ease;}' +
          '.hide{position:fixed;display:none;pointer-events:auto;-webkit-appearance:none;border:0;margin:0;' +
          'font:600 16px -apple-system,system-ui,sans-serif;color:#fff;background:#0a84ff;border-radius:999px;' +
          'padding:9px 22px;box-shadow:0 6px 18px rgba(0,0,0,.28);transform:translateX(-50%);' +
          '-webkit-tap-highlight-color:transparent;}' +
          '</style><div class="box"></div><button class="hide" type="button">Hide</button>';
        box = root.querySelector('.box');
        btn = root.querySelector('.hide');
        btn.addEventListener('click', function (e) {
          e.preventDefault(); e.stopPropagation(); hideSelected();
        }, true);
        style = document.createElement('style');
        // iOS only sends clicks from "clickable" elements; long-press menus and text selection would get in the way.
        style.textContent = 'html.prisim-hiding, html.prisim-hiding * { cursor: pointer !important; ' +
          '-webkit-user-select: none !important; user-select: none !important; -webkit-touch-callout: none !important; }';
      }

      function isOurs(e) { return host && e.composedPath && e.composedPath().indexOf(host) >= 0; }

      function usable(el) {
        return el && el.nodeType === 1 && el !== document.body && el !== document.documentElement;
      }

      // The smallest reasonably sized block around the tap.
      function pick(target) {
        var el = target && target.nodeType === 1 ? target : (target && target.parentElement);
        while (usable(el)) {
          var r = el.getBoundingClientRect();
          if (getComputedStyle(el).display !== 'inline' && r.width * r.height >= 2400) return el;
          el = el.parentElement;
        }
        return null;
      }

      function place() {
        if (!selected || !selected.isConnected) {
          selected = null; box.style.display = 'none'; btn.style.display = 'none'; return;
        }
        var r = selected.getBoundingClientRect();
        var vw = window.innerWidth, vh = window.innerHeight;
        var left = Math.max(2, r.left), top = Math.max(2, r.top);
        var right = Math.min(vw - 2, r.right), bottom = Math.min(vh - 2, r.bottom);
        box.style.display = 'block';
        box.style.left = left + 'px'; box.style.top = top + 'px';
        box.style.width = Math.max(0, right - left) + 'px'; box.style.height = Math.max(0, bottom - top) + 'px';
        btn.style.display = 'block';
        var cx = Math.min(vw - 60, Math.max(60, (left + right) / 2));
        var by = bottom + 12;
        if (by + 44 > vh - 120) by = top - 56;
        if (by < 8) by = Math.min(vh - 170, Math.max(top + 12, (top + bottom) / 2 - 20));
        btn.style.left = cx + 'px'; btn.style.top = by + 'px';
      }

      function loop() { place(); raf = active ? requestAnimationFrame(loop) : 0; }

      function onClick(e) {
        if (!active || isOurs(e)) return;
        e.preventDefault(); e.stopImmediatePropagation();
        var next;
        if (selected && (e.target === selected || selected.contains(e.target))) {
          // Tapping the selection again grows it to its container.
          next = usable(selected.parentElement) ? selected.parentElement : selected;
        } else {
          next = pick(e.target);
        }
        selected = next;
        place();
      }

      function clickable() {}

      function swallow(e) {
        if (!active || isOurs(e)) return;
        e.stopImmediatePropagation();
      }

      function hideSelected() {
        var el = selected;
        if (!el) return;
        selected = null; place();
        var item = { el: el, style: el.getAttribute('style'), timer: 0 };
        stack.push(item);
        el.style.setProperty('transition', 'opacity .32s ease, filter .32s ease, transform .32s ease', 'important');
        el.style.setProperty('opacity', '0', 'important');
        el.style.setProperty('filter', 'blur(8px)', 'important');
        el.style.setProperty('transform', 'scale(0.96)', 'important');
        item.timer = setTimeout(function () { item.timer = 0; el.style.setProperty('display', 'none', 'important'); }, 330);
        post();
      }

      function undo() {
        var item = stack.pop();
        if (item) {
          // An Undo within the fade-out must cancel the pending `display: none`, or it re-hid the restored element.
          if (item.timer) { clearTimeout(item.timer); item.timer = 0; }
          if (item.style === null) item.el.removeAttribute('style'); else item.el.setAttribute('style', item.style);
          try { item.el.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 260, easing: 'ease-out' }); } catch (e) {}
        }
        post();
        return stack.length;
      }

      var events = ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'touchstart', 'touchend', 'auxclick', 'dblclick'];

      function start() {
        if (active) return;
        if (!host) build();
        active = true;
        (document.body || document.documentElement).appendChild(host);
        (document.head || document.documentElement).appendChild(style);
        document.documentElement.classList.add('prisim-hiding');
        window.addEventListener('click', onClick, true);
        // iOS only sends taps as clicks to "clickable" nodes: a click listener on `window` (not a node) and the
        // `cursor: pointer` above don't count, so on pages without click handlers of their own a tap did nothing.
        // A listener on the document makes every element clickable; `onClick` on `window` still runs first.
        document.addEventListener('click', clickable, true);
        events.forEach(function (t) { window.addEventListener(t, swallow, { capture: true, passive: true }); });
        if (!raf) raf = requestAnimationFrame(loop);
        post();
      }

      function stop() {
        active = false; selected = null;
        if (raf) { cancelAnimationFrame(raf); raf = 0; }
        window.removeEventListener('click', onClick, true);
        document.removeEventListener('click', clickable, true);
        events.forEach(function (t) { window.removeEventListener(t, swallow, { capture: true, passive: true }); });
        document.documentElement.classList.remove('prisim-hiding');
        if (host && host.parentNode) host.parentNode.removeChild(host);
        if (style && style.parentNode) style.parentNode.removeChild(style);
      }

      P.hide = { start: start, stop: stop, undo: undo, hide: hideSelected,
        count: function () { return stack.length; } };
      start();
      return stack.length;
    })();
    """#
}

/// The floating glass controls shown while Hide Distracting Items is on: Undo · hint · Done.
struct HideDistractionsBar: View {
    @ObservedObject var tab: BrowserTab
    var floating: Bool = true

    var body: some View {
        if tab.isHidingDistractions {
            HStack(spacing: 10) {
                Button {
                    HideDistractingItems.undo(on: tab)
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tab.hiddenDistractionCount == 0)
                .opacity(tab.hiddenDistractionCount == 0 ? 0.45 : 1)
                .accessibilityIdentifier("HideDistractionsUndo")

                VStack(spacing: 1) {
                    Text("Hide Distracting Items")
                        .font(.system(size: 14, weight: .semibold))
                    Text(tab.hiddenDistractionCount == 0
                         ? "Tap an item on the page"
                         : "\(tab.hiddenDistractionCount) hidden · until reload")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)

                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        HideDistractingItems.finish(on: tab)
                    }
                } label: {
                    Text("Done")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 40)
                        .background(Capsule().fill(Color.accentColor))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("HideDistractionsDone")
            }
            .padding(6)
            .modifier(HideDistractionsBarBackground(floating: floating))
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct HideDistractionsBarBackground: ViewModifier {
    let floating: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if floating {
            content
                .liquidGlass(.capsule, interactive: false)
                .padding(.horizontal, 14)
        } else {
            content
                .padding(.horizontal, 8)
                .background(.bar)
                .overlay(Divider(), alignment: .top)
        }
    }
}
