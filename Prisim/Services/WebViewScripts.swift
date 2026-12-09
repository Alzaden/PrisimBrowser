import Foundation

/// JavaScript payloads injected into the active WKWebView for Spark's page snapshots and takeover actions.
enum WebViewScripts {
    /// Spark's page snapshot: a pruned accessibility / semantic tree instead of raw DOM or page text.
    ///
    /// One line per meaningful node, in document order, across open Shadow DOM and same-origin iframes:
    /// `[e12] button "Add to cart" disabled`, `[e3] textbox "Search" value="cats" focused`, `heading(2) "Reviews"`,
    /// `text "Free shipping over $50"`. Interactive nodes get a short ref (`eN`, N = the `id` Spark's actions use);
    /// the elements themselves are kept in `window.__prisim.agent.refs` (Prisim's isolated helper world), so actions
    /// reach nodes inside shadow roots and frames that `querySelector` can't, without marking up the page's DOM.
    ///
    /// The output is budgeted (`budget` characters): in-viewport controls first, then headings, off-screen controls,
    /// visible text and off-screen text, so a multi-step task fits Apple FoundationModels' 4,096-token context. The
    /// raw `innerText` fallback (`text`) is only added when the tree has almost nothing labelled (canvas apps, visual
    /// widgets); `visual` lists large unlabelled canvases / videos / SVGs. Secret field values are never included.
    static func snapshotScript(budget: Int) -> String {
        return #"""
    (function(BUDGET) {
        const P = window.__prisim = window.__prisim || {};
        const A = P.agent = { refs: [null] };
        const vw = window.innerWidth, vh = window.innerHeight;
        const lines = [];
        const elements = [];
        const visual = [];
        let visited = 0;
        let labelled = 0;
        const MAX_NODES = 8000;
        const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, META: 1, LINK: 1, BR: 1, WBR: 1 };
        const INLINE = { A: 1, SPAN: 1, B: 1, I: 1, EM: 1, STRONG: 1, SMALL: 1, CODE: 1, ABBR: 1, MARK: 1, SUB: 1, SUP: 1,
            U: 1, S: 1, TIME: 1, Q: 1, CITE: 1, LABEL: 1, FONT: 1, BDI: 1, BDO: 1, DATA: 1, VAR: 1, KBD: 1, SAMP: 1 };
        const ROLES = { button: 1, link: 1, checkbox: 1, radio: 1, switch: 1, tab: 1, menuitem: 1, menuitemcheckbox: 1,
            menuitemradio: 1, option: 1, combobox: 1, textbox: 1, searchbox: 1, slider: 1, spinbutton: 1, treeitem: 1,
            listbox: 1, gridcell: 0 };
        const clean = (t, n) => String(t || '').replace(/\s+/g, ' ').trim().slice(0, n || 80);

        function rectInfo(el) {
            const rects = el.getClientRects();
            if (!rects.length) return null;
            const r = el.getBoundingClientRect();
            return { w: r.width, h: r.height, inView: r.bottom > 0 && r.right > 0 && r.top < vh && r.left < vw };
        }
        function hidden(el) {
            if (el.hidden || el.getAttribute('aria-hidden') === 'true' || el.inert) return true;
            const st = el.ownerDocument.defaultView.getComputedStyle(el);
            return st.visibility === 'hidden' || st.display === 'none' || parseFloat(st.opacity) === 0;
        }
        function byIds(el, attr) {
            const ids = (el.getAttribute(attr) || '').split(/\s+/).filter(Boolean);
            if (!ids.length) return '';
            const root = el.getRootNode();
            return ids.map(id => { const t = root.getElementById ? root.getElementById(id) : null; return t ? t.textContent : ''; }).join(' ');
        }
        function textName(el) {
            let t = clean(el.innerText !== undefined && el.ownerDocument === document ? el.innerText : el.textContent, 80);
            if (t) return t;
            const img = el.querySelector && el.querySelector('img[alt]:not([alt=""]), svg title, [aria-label]');
            if (img) return clean(img.getAttribute('alt') || img.getAttribute('aria-label') || img.textContent, 80);
            return '';
        }
        function accName(el, role, tag) {
            let n = clean(byIds(el, 'aria-labelledby')) || clean(el.getAttribute('aria-label'));
            if (n) return n;
            if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
                if (el.labels && el.labels.length) { n = clean(el.labels[0].textContent); if (n) return n; }
                const type = (el.type || '').toLowerCase();
                if (type === 'submit' || type === 'button' || type === 'reset') return clean(el.value) || type;
                if (type === 'image') return clean(el.alt) || 'image button';
                n = clean(el.getAttribute('placeholder'));
                if (n) return n;
            } else if (tag === 'IMG') {
                return clean(el.getAttribute('alt'));
            } else {
                n = textName(el);
                if (n) return n;
            }
            return clean(el.getAttribute('title')) || clean(el.getAttribute('name'), 40);
        }
        function roleOf(el, tag) {
            const explicit = (el.getAttribute('role') || '').split(' ')[0].toLowerCase();
            if (explicit && ROLES[explicit] !== undefined) return explicit;
            if (explicit === 'heading') return 'heading';
            switch (tag) {
            case 'A': return el.hasAttribute('href') ? 'link' : '';
            case 'BUTTON': case 'SUMMARY': return 'button';
            case 'SELECT': return el.multiple ? 'listbox' : 'combobox';
            case 'TEXTAREA': return 'textbox';
            case 'INPUT': {
                const t = (el.type || 'text').toLowerCase();
                if (t === 'hidden') return '';
                if (t === 'checkbox' || t === 'radio') return t;
                if (t === 'range') return 'slider';
                if (t === 'number') return 'spinbutton';
                if (t === 'search') return 'searchbox';
                if (t === 'submit' || t === 'button' || t === 'reset' || t === 'image') return 'button';
                return 'textbox';
            }
            }
            if (el.isContentEditable && (el.parentElement === null || !el.parentElement.isContentEditable)) return 'textbox';
            if (el.hasAttribute('onclick') || (el.tabIndex >= 0 && el.hasAttribute('tabindex') && explicit !== 'presentation')) return 'clickable';
            return '';
        }
        function secret(el) {
            if (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA') return false;
            const type = (el.type || '').toLowerCase();
            const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
            return type === 'password' || /(^|\s)cc-/.test(ac) || ac.indexOf('one-time-code') !== -1 || ac.indexOf('password') !== -1;
        }
        function stateOf(el, role, tag) {
            const out = [];
            if (role === 'textbox' || role === 'searchbox' || role === 'spinbutton' || role === 'slider' || role === 'combobox' || role === 'listbox') {
                let v = '';
                if (tag === 'SELECT') v = Array.from(el.selectedOptions || []).map(o => o.textContent).join(', ');
                else if (el.isContentEditable) v = el.textContent;
                else if (el.value !== undefined) v = el.value;
                if (secret(el)) { if (v) out.push('value=•••'); }
                else if (clean(v)) out.push('value="' + clean(v, 60) + '"');
            }
            if (tag === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio')) out.push(el.checked ? 'checked' : 'unchecked');
            const ac = el.getAttribute('aria-checked'); if (ac && tag !== 'INPUT') out.push(ac === 'true' ? 'checked' : ac === 'mixed' ? 'mixed' : 'unchecked');
            const ex = el.getAttribute('aria-expanded'); if (ex) out.push(ex === 'true' ? 'expanded' : 'collapsed');
            if (tag === 'SUMMARY' && el.parentElement && el.parentElement.tagName === 'DETAILS') out.push(el.parentElement.open ? 'expanded' : 'collapsed');
            if (el.getAttribute('aria-pressed') === 'true') out.push('pressed');
            if (el.getAttribute('aria-selected') === 'true') out.push('selected');
            const cur = el.getAttribute('aria-current'); if (cur && cur !== 'false') out.push('current');
            if (el.disabled || el.getAttribute('aria-disabled') === 'true') out.push('disabled');
            if (el.required || el.getAttribute('aria-required') === 'true') out.push('required');
            if (el.ownerDocument.activeElement === el) out.push('focused');
            if (role === 'link') {
                const href = el.getAttribute('href') || '';
                if (href && href[0] !== '#' && href.slice(0, 11).toLowerCase() !== 'javascript:') {
                    try {
                        const u = new URL(el.href, location.href);
                        out.push('→ ' + (u.host === location.host ? '' : u.host) + clean(u.pathname + u.search, 50));
                    } catch (e) {}
                }
            }
            return out.length ? ' ' + out.join(' ') : '';
        }

        // Text is gathered per block element and flushed as one `text "…"` line. Links inside running text stay in
        // it as `[eN] name` (so prose keeps its meaning and its refs); a block that is only links (nav bars, lists)
        // becomes one `[eN] link "…"` line per link instead.
        let textBuf = '', textBlock = null, textInView = false, plainChars = 0, textRefs = [];
        function flushText() {
            if (textRefs.length && plainChars < 3) {
                textRefs.forEach(r => lines.push(r));
            } else {
                const t = clean(textBuf, textRefs.length ? 320 : 160);
                if (t.length > 1) {
                    const anyRefInView = textRefs.some(r => r.p === 0);
                    lines.push({ s: 'text "' + t + '"', p: textRefs.length ? (anyRefInView ? 0 : 2) : (textInView ? 3 : 4) });
                }
            }
            textBuf = ''; textBlock = null; textInView = false; plainChars = 0; textRefs = [];
        }
        function blockOf(node) {
            let e = node.parentElement;
            while (e && INLINE[e.tagName]) e = e.parentElement;
            return e;
        }

        // A link joins the surrounding block's text (see `flushText`).
        function emitInlineLink(el, info) {
            const name = accName(el, 'link', 'A');
            const id = A.refs.length;
            A.refs.push(el);
            if (name) labelled++;
            const full = '[e' + id + '] link' + (name ? ' "' + name.replace(/"/g, "'") + '"' : '') + stateOf(el, 'link', 'A');
            elements.push({ id: id, role: 'link', name: name });
            const block = blockOf(el);
            if (block !== textBlock) { flushText(); textBlock = block; }
            textBuf += ' [e' + id + '] ' + (name || 'link');
            textRefs.push({ s: full, p: info.inView ? 0 : 2 });
            if (info.inView) textInView = true;
        }

        function emit(el, role, tag, info, depth) {
            flushText();
            const name = accName(el, role, tag);
            if (role === 'clickable' && !name) return false;
            const id = A.refs.length;
            A.refs.push(el);
            if (name) labelled++;
            const line = '[e' + id + '] ' + role + (name ? ' "' + name.replace(/"/g, "'") + '"' : '') + stateOf(el, role, tag);
            lines.push({ s: line, p: info.inView ? 0 : 2 });
            elements.push({ id: id, role: role, name: name });
            return true;
        }

        function walk(node, depth, frameLabel) {
            if (visited++ > MAX_NODES) return;
            if (node.nodeType === 3) {
                const v = node.nodeValue;
                if (!v || !/\S/.test(v)) return;
                const block = blockOf(node);
                if (block !== textBlock) { flushText(); textBlock = block; }
                textBuf += ' ' + v;
                plainChars += v.replace(/[\s|·•,;:\/()\[\]-]+/g, '').length;
                if (!textInView && block) { const r = block.getBoundingClientRect(); textInView = r.bottom > 0 && r.top < vh; }
                return;
            }
            if (node.nodeType !== 1) {
                if (node.nodeType === 11) for (let c = node.firstChild; c; c = c.nextSibling) walk(c, depth, frameLabel);
                return;
            }
            const el = node, tag = el.tagName.toUpperCase();
            if (SKIP[tag]) return;
            // A label's text is already its control's accessible name.
            if (tag === 'LABEL' && el.control) return;
            if (hidden(el)) return;
            const info = rectInfo(el);
            if (tag === 'IFRAME' || tag === 'FRAME') {
                let doc = null;
                try { doc = el.contentDocument; } catch (e) {}
                flushText();
                if (doc && doc.body && info) {
                    lines.push({ s: 'frame "' + clean(el.title || el.name || (doc.title || ''), 40) + '"', p: 1 });
                    walk(doc.body, depth + 1, true);
                    flushText();
                }
                return;
            }
            if (tag === 'CANVAS' || tag === 'VIDEO' || tag === 'SVG') {
                const name = clean(el.getAttribute('aria-label')) || clean(byIds(el, 'aria-labelledby'));
                if (info && !name && info.w >= 120 && info.h >= 80) {
                    visual.push(tag.toLowerCase() + ' ' + Math.round(info.w) + 'x' + Math.round(info.h));
                    lines.push({ s: tag.toLowerCase() + ' (unlabelled ' + Math.round(info.w) + 'x' + Math.round(info.h) + ')', p: info.inView ? 1 : 4 });
                } else if (info && name) {
                    lines.push({ s: 'img "' + name + '"', p: 3 });
                }
                return;
            }
            if (!info && el.ownerDocument.defaultView.getComputedStyle(el).display !== 'contents') return;
            const role = roleOf(el, tag);
            if (role === 'link' && info) { emitInlineLink(el, info); return; }
            if (role && info) {
                if (emit(el, role, tag, info, depth)) {
                    // A control's name already covers its text; only walk into composite widgets.
                    if (tag === 'SELECT' || (role !== 'listbox' && role !== 'combobox' && role !== 'clickable')) return;
                }
            } else if (/^H[1-6]$/.test(tag) || (el.getAttribute('role') || '') === 'heading') {
                flushText();
                const lvl = /^H[1-6]$/.test(tag) ? tag[1] : (el.getAttribute('aria-level') || '2');
                const name = clean(el.textContent, 100);
                if (name) { lines.push({ s: 'heading(' + lvl + ') "' + name + '"', p: 1 }); labelled++; }
                return;
            } else if (tag === 'IMG' && info && info.w >= 40 && info.h >= 24) {
                const alt = clean(el.getAttribute('alt'));
                if (alt) lines.push({ s: 'img "' + alt + '"', p: info.inView ? 3 : 4 });
                return;
            }
            const root = el.shadowRoot;
            if (root) { walk(root, depth + 1, frameLabel); return; }
            if (tag === 'SLOT') {
                const assigned = el.assignedNodes ? el.assignedNodes({ flatten: true }) : [];
                if (assigned.length) { assigned.forEach(n => walk(n, depth, frameLabel)); return; }
            }
            for (let c = el.firstChild; c; c = c.nextSibling) walk(c, depth + 1, frameLabel);
            if (!INLINE[tag]) flushText();
        }

        if (document.body) walk(document.body, 0, false);
        flushText();

        // Budget: keep the most useful lines (by priority), then print them in document order.
        const order = lines.map((l, i) => i).sort((a, b) => lines[a].p - lines[b].p || a - b);
        const keep = new Set();
        let used = 0, dropped = 0;
        for (const i of order) {
            const cost = lines[i].s.length + 1;
            if (used + cost > BUDGET) { dropped++; continue; }
            used += cost; keep.add(i);
        }
        let tree = lines.filter((l, i) => keep.has(i)).map(l => l.s).join('\n');
        if (dropped) tree += '\n… (' + dropped + ' more nodes; scroll to see the rest)';

        // DOM-text fallback only when the tree has almost nothing labelled (canvas apps, visual widgets).
        let text = '';
        if (labelled < 3 && document.body) {
            text = String(document.body.innerText || '').replace(/\n{3,}/g, '\n\n').trim().slice(0, Math.max(400, BUDGET - used));
        }
        const focused = document.activeElement && A.refs.indexOf(document.activeElement);
        return JSON.stringify({
            url: location.href,
            title: document.title || '',
            tree: tree,
            text: text,
            visual: visual.slice(0, 8),
            elements: elements.slice(0, 400),
            scroll: { y: Math.round(window.scrollY), height: Math.round(document.documentElement.scrollHeight), viewport: vh },
            focused: focused > 0 ? focused : undefined
        });
    })(\#(budget));
    """#
    }

    /// The element behind ref `eN` from the last snapshot (same document), as a JS expression.
    private static func refLookup(_ id: Int) -> String {
        "(function(){var P=window.__prisim,A=P&&P.agent,e=A&&A.refs[\(id)];return e&&e.isConnected?e:null;})()"
    }

    /// Clicks element `eN`: scrolls it into view, focuses it and dispatches pointer/mouse events + `.click()`.
    /// With `preferNativeLinkNavigation` (iOS 27+, where WebKit no longer records `isTrusted == false` script clicks
    /// in `WKWebView.backForwardList`) a plain `<a href>` link isn't clicked: its URL is returned as `navigate`, and
    /// Swift loads it with `webView.load(_:)` so the user's Back history stays intact.
    static func clickScript(id: Int, preferNativeLinkNavigation: Bool = false) -> String {
        return """
        (function() {
            const el = \(refLookup(id));
            if (!el) return JSON.stringify({ ok: false, error: 'Element not found: e\(id). Take a fresh look at the page.' });
            if (\(preferNativeLinkNavigation ? "true" : "false")) {
                const a = el.closest ? el.closest('a[href]') : null;
                const target = a ? (a.getAttribute('target') || '').toLowerCase() : '';
                if (a && !a.hasAttribute('download') && (target === '' || target === '_self' || target === '_top' || target === '_parent')
                    && a.ownerDocument === document) {
                    try {
                        const u = new URL(a.href, location.href);
                        const here = new URL(location.href);
                        const sameDocument = u.origin === here.origin && u.pathname === here.pathname && u.search === here.search;
                        if ((u.protocol === 'https:' || u.protocol === 'http:') && !sameDocument) {
                            return JSON.stringify({ ok: true, navigate: u.href });
                        }
                    } catch (e) {}
                }
            }
            el.scrollIntoView({ behavior: 'auto', block: 'center', inline: 'center' });
            try { el.focus({ preventScroll: true }); } catch (e) {}
            const rect = el.getBoundingClientRect();
            const cx = rect.left + rect.width / 2;
            const cy = rect.top + rect.height / 2;
            const view = el.ownerDocument.defaultView || window;
            const evtOpts = { bubbles: true, cancelable: true, composed: true, view: view, clientX: cx, clientY: cy };
            ['pointerdown', 'mousedown', 'pointerup', 'mouseup'].forEach(function(type) {
                try {
                    const evt = type.startsWith('pointer')
                        ? new view.PointerEvent(type, evtOpts)
                        : new view.MouseEvent(type, evtOpts);
                    el.dispatchEvent(evt);
                } catch (e) {}
            });
            el.click();
            return JSON.stringify({ ok: true });
        })();
        """
    }

    /// Focuses element `eN`, sets its value using the native React/Vue setters, dispatches input/change, and
    /// optionally submits.
    static func typeScript(id: Int, text: String, submit: Bool) -> String {
        let jsonTextData = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let jsonArrayStr = String(data: jsonTextData, encoding: .utf8) ?? "[\"\"]"
        let escapedTextExpr = "\(jsonArrayStr)[0]"
        let submitFlag = submit ? "true" : "false"

        return """
        (function() {
            const el = \(refLookup(id));
            if (!el) return JSON.stringify({ ok: false, error: 'Element not found: e\(id). Take a fresh look at the page.' });
            const textToType = \(escapedTextExpr);
            const shouldSubmit = \(submitFlag);
            const view = el.ownerDocument.defaultView || window;

            el.scrollIntoView({ behavior: 'auto', block: 'center', inline: 'center' });
            el.focus();

            const tag = el.tagName.toLowerCase();
            if (el.isContentEditable) {
                el.innerText = textToType;
                el.dispatchEvent(new view.InputEvent('input', { bubbles: true, composed: true, data: textToType, inputType: 'insertText' }));
                el.dispatchEvent(new view.Event('change', { bubbles: true }));
            } else {
                const proto = tag === 'textarea'
                    ? view.HTMLTextAreaElement.prototype
                    : view.HTMLInputElement.prototype;
                const descriptor = Object.getOwnPropertyDescriptor(proto, 'value');
                if (descriptor && descriptor.set) {
                    descriptor.set.call(el, textToType);
                } else {
                    el.value = textToType;
                }
                el.dispatchEvent(new view.Event('input', { bubbles: true, composed: true }));
                el.dispatchEvent(new view.Event('change', { bubbles: true }));
            }

            if (shouldSubmit) {
                const keyOpts = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true, composed: true };
                el.dispatchEvent(new view.KeyboardEvent('keydown', keyOpts));
                el.dispatchEvent(new view.KeyboardEvent('keypress', keyOpts));
                el.dispatchEvent(new view.KeyboardEvent('keyup', keyOpts));
                const form = el.form || el.closest('form');
                if (form) {
                    if (typeof form.requestSubmit === 'function') {
                        try { form.requestSubmit(); } catch (e) { form.submit(); }
                    } else {
                        form.submit();
                    }
                }
            }

            return JSON.stringify({ ok: true });
        })();
        """
    }

    /// Smoothly scrolls the viewport by 70% of window.innerHeight.
    static func scrollScript(direction: String) -> String {
        let sign = (direction.lowercased() == "up") ? "-1" : "1"
        return """
        (function() {
            const delta = Math.round(window.innerHeight * 0.7) * (\(sign));
            window.scrollBy({ top: delta, behavior: 'smooth' });
            return JSON.stringify({ ok: true, delta: delta });
        })();
        """
    }

    /// Collects visible text nodes on the current page without leaving the URL.
    static let extractTextNodesScript: String = #"""
    (function() {
        const skipTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'CODE', 'PRE', 'TEXTAREA', 'INPUT', 'SVG']);
        if (!window.__agTranslateEntries) {
            window.__agTranslateEntries = [];
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
            let node;
            while ((node = walker.nextNode())) {
                const parent = node.parentElement;
                if (!parent || skipTags.has(parent.tagName)) continue;
                const style = window.getComputedStyle(parent);
                if (style.display === 'none' || style.visibility === 'hidden') continue;
                const raw = node.nodeValue || '';
                const trimmed = raw.trim();
                if (trimmed.length < 2) continue;
                if (/^[\d\s\p{P}\p{S}]+$/u.test(trimmed)) continue;
                window.__agTranslateEntries.push({ node: node, orig: raw, trimmed: trimmed });
            }
        }
        const unique = [];
        const seen = new Set();
        for (const entry of window.__agTranslateEntries) {
            if (!seen.has(entry.trimmed)) {
                seen.add(entry.trimmed);
                unique.push(entry.trimmed);
                if (unique.length >= 150) break;
            }
        }
        return JSON.stringify(unique);
    })();
    """#

    /// Applies translated strings in-place to the saved DOM text nodes.
    static func applyTranslationsScript(map: [String: String]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: map)) ?? Data("{}".utf8)
        let jsonStr = String(data: data, encoding: .utf8) ?? "{}"
        return """
        (function() {
            const map = \(jsonStr);
            const entries = window.__agTranslateEntries || [];
            let count = 0;
            for (const entry of entries) {
                const translated = map[entry.trimmed];
                if (translated && entry.node && entry.node.isConnected) {
                    const leading = entry.orig.match(/^\\s*/)[0];
                    const trailing = entry.orig.match(/\\s*$/)[0];
                    entry.node.nodeValue = leading + translated + trailing;
                    count++;
                }
            }
            return count;
        })();
        """
    }

    /// Restores all translated text nodes back to their original text without reloading.
    static let restoreOriginalScript: String = #"""
    (function() {
        const entries = window.__agTranslateEntries || [];
        for (const entry of entries) {
            if (entry.node && entry.node.isConnected) {
                entry.node.nodeValue = entry.orig;
            }
        }
        window.__agTranslateEntries = null;
        return true;
    })();
    """#

    /// Highlights matching text on the page and returns {count, current}.
    static func findInPageScript(query: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [query])) ?? Data("[\"\"]".utf8)
        let arrStr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return """
        (function() {
            function clearMarks() {
                document.querySelectorAll('mark.ag-find-mark').forEach(function(m) {
                    const parent = m.parentNode;
                    if (!parent) return;
                    parent.replaceChild(document.createTextNode(m.textContent || ''), m);
                    parent.normalize();
                });
            }
            clearMarks();
            const q = (\(arrStr)[0] || '').trim();
            if (!q) return JSON.stringify({ count: 0, current: 0 });

            if (!document.getElementById('ag-find-style')) {
                const st = document.createElement('style');
                st.id = 'ag-find-style';
                st.textContent = 'mark.ag-find-mark{background:#facc15;color:#000;border-radius:2px;padding:0 1px;} mark.ag-find-mark.ag-find-active{background:#fb923c;color:#000;outline:2px solid #fff;}';
                (document.head || document.documentElement).appendChild(st);
            }

            const qLower = q.toLowerCase();
            const skip = new Set(['SCRIPT','STYLE','NOSCRIPT','TEXTAREA','INPUT','MARK']);
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
            const nodes = [];
            let n;
            while ((n = walker.nextNode())) {
                if (!n.parentElement || skip.has(n.parentElement.tagName)) continue;
                if ((n.nodeValue || '').toLowerCase().includes(qLower)) nodes.push(n);
            }

            let count = 0;
            for (const textNode of nodes) {
                const val = textNode.nodeValue || '';
                const lower = val.toLowerCase();
                let pos = 0;
                const frag = document.createDocumentFragment();
                while (true) {
                    const idx = lower.indexOf(qLower, pos);
                    if (idx === -1) break;
                    if (idx > pos) frag.appendChild(document.createTextNode(val.slice(pos, idx)));
                    const mark = document.createElement('mark');
                    mark.className = 'ag-find-mark';
                    mark.textContent = val.slice(idx, idx + q.length);
                    frag.appendChild(mark);
                    count++;
                    pos = idx + q.length;
                    if (count >= 250) break;
                }
                if (pos < val.length) frag.appendChild(document.createTextNode(val.slice(pos)));
                if (textNode.parentNode) textNode.parentNode.replaceChild(frag, textNode);
                if (count >= 250) break;
            }

            const marks = Array.from(document.querySelectorAll('mark.ag-find-mark'));
            window.__agFindIndex = 0;
            if (marks.length > 0) {
                marks[0].classList.add('ag-find-active');
                marks[0].scrollIntoView({ behavior: 'smooth', block: 'center' });
            }
            return JSON.stringify({ count: marks.length, current: marks.length > 0 ? 1 : 0 });
        })();
        """
    }

    static func stepFindMatchScript(delta: Int) -> String {
        return """
        (function() {
            const marks = Array.from(document.querySelectorAll('mark.ag-find-mark'));
            if (!marks.length) return JSON.stringify({ count: 0, current: 0 });
            marks.forEach(m => m.classList.remove('ag-find-active'));
            let idx = (window.__agFindIndex || 0) + (\(delta));
            if (idx < 0) idx = marks.length - 1;
            if (idx >= marks.length) idx = 0;
            window.__agFindIndex = idx;
            marks[idx].classList.add('ag-find-active');
            marks[idx].scrollIntoView({ behavior: 'smooth', block: 'center' });
            return JSON.stringify({ count: marks.length, current: idx + 1 });
        })();
        """
    }

    static let clearFindHighlightsScript: String = #"""
    (function() {
        document.querySelectorAll('mark.ag-find-mark').forEach(function(m) {
            const parent = m.parentNode;
            if (!parent) return;
            parent.replaceChild(document.createTextNode(m.textContent || ''), m);
            parent.normalize();
        });
        return true;
    })();
    """#

    /// Extracts main article title, host, and paragraphs for distraction-free Reader View.
    static let extractReaderArticleScript: String = #"""
    (function() {
        const root = document.querySelector('article')
            || document.querySelector('main')
            || document.querySelector('[role="main"]')
            || document.body;
        const blocks = [];
        const seen = new Set();
        const candidates = root ? root.querySelectorAll('h1, h2, h3, p, li, blockquote') : [];
        for (const el of candidates) {
            const style = window.getComputedStyle(el);
            if (style.display === 'none' || style.visibility === 'hidden') continue;
            const txt = (el.innerText || '').replace(/\s+/g, ' ').trim();
            if (txt.length < 25 || seen.has(txt)) continue;
            seen.add(txt);
            blocks.push({ tag: el.tagName.toLowerCase(), text: txt });
            if (blocks.length >= 160) break;
        }
        return JSON.stringify({
            title: document.title || window.location.hostname,
            url: window.location.href,
            blocks: blocks
        });
    })();
    """#
}
