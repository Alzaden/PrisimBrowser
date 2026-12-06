import Foundation

/// JavaScript payloads injected into the active WKWebView for DOM snapshots and takeover actions.
enum WebViewScripts {
    /// Assigns `data-ag-id` to visible interactive elements and returns a JSON snapshot string.
    static let snapshotScript: String = #"""
    (function() {
        const prev = document.querySelectorAll('[data-ag-id]');
        for (const el of prev) {
            el.removeAttribute('data-ag-id');
        }

        const selector = 'a, button, input, textarea, select, [role="button"], [contenteditable="true"]';
        const candidates = Array.from(document.querySelectorAll(selector));
        const elements = [];
        let nextId = 1;

        function isVisible(el) {
            if (!el) return false;
            const style = window.getComputedStyle(el);
            if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) {
                return false;
            }
            const rect = el.getBoundingClientRect();
            if (rect.width <= 0 || rect.height <= 0) {
                return false;
            }
            if (el.disabled) {
                return false;
            }
            return true;
        }

        function getLabel(el) {
            const aria = el.getAttribute('aria-label');
            if (aria && aria.trim()) return aria.trim().slice(0, 120);

            if (el.id) {
                const lbl = document.querySelector('label[for="' + CSS.escape(el.id) + '"]');
                if (lbl && lbl.innerText && lbl.innerText.trim()) {
                    return lbl.innerText.trim().slice(0, 120);
                }
            }

            const title = el.getAttribute('title');
            if (title && title.trim()) return title.trim().slice(0, 120);

            const txt = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
            if (txt) return txt.slice(0, 120);

            const alt = el.getAttribute('alt');
            if (alt && alt.trim()) return alt.trim().slice(0, 120);

            return '';
        }

        // Fields whose current value must never leave the device (passwords, card data, one-time codes).
        function isSensitive(el, tag, type) {
            if (tag !== 'input' && tag !== 'textarea') return false;
            if (type === 'password' || type === 'hidden') return true;
            const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
            return /(^|\s)cc-/.test(ac)
                || ac.indexOf('one-time-code') !== -1
                || ac.indexOf('current-password') !== -1
                || ac.indexOf('new-password') !== -1;
        }

        for (const el of candidates) {
            if (!isVisible(el)) continue;

            const tag = el.tagName.toLowerCase();
            const type = (el.getAttribute('type') || '').toLowerCase();
            if (tag === 'input' && type === 'hidden') continue;

            const agId = nextId++;
            el.setAttribute('data-ag-id', String(agId));

            const sensitive = isSensitive(el, tag, type);
            elements.push({
                id: agId,
                tag: tag,
                type: type || (el.getAttribute('role') || ''),
                label: getLabel(el),
                placeholder: (el.getAttribute('placeholder') || '').slice(0, 100),
                value: sensitive
                    ? ''
                    : (el.value !== undefined && el.value !== null)
                        ? String(el.value).slice(0, 100)
                        : (el.isContentEditable ? (el.innerText || '').slice(0, 100) : ''),
                redacted: sensitive || undefined
            });

            if (elements.length >= 150) break;
        }

        const bodyText = (document.body && document.body.innerText)
            ? document.body.innerText.replace(/\n{3,}/g, '\n\n').trim().slice(0, 4000)
            : '';

        return JSON.stringify({
            url: window.location.href,
            title: document.title || '',
            text: bodyText,
            elements: elements
        });
    })();
    """#

    /// Scrolls element into view and triggers pointer/mouse events + `.click()`.
    static func clickScript(id: Int) -> String {
        return """
        (function() {
            const el = document.querySelector('[data-ag-id="\(id)"]');
            if (!el) return JSON.stringify({ ok: false, error: 'Element not found: \(id)' });
            el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'center' });
            try { el.focus({ preventScroll: true }); } catch (e) {}
            const rect = el.getBoundingClientRect();
            const cx = rect.left + rect.width / 2;
            const cy = rect.top + rect.height / 2;
            const evtOpts = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy };
            ['pointerdown', 'mousedown', 'pointerup', 'mouseup'].forEach(function(type) {
                try {
                    const evt = type.startsWith('pointer')
                        ? new PointerEvent(type, evtOpts)
                        : new MouseEvent(type, evtOpts);
                    el.dispatchEvent(evt);
                } catch (e) {}
            });
            el.click();
            return JSON.stringify({ ok: true });
        })();
        """
    }

    /// Focuses element, sets value using native React/Vue setters, dispatches input/change, and optionally submits.
    static func typeScript(id: Int, text: String, submit: Bool) -> String {
        let jsonTextData = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let jsonArrayStr = String(data: jsonTextData, encoding: .utf8) ?? "[\"\"]"
        let escapedTextExpr = "\(jsonArrayStr)[0]"
        let submitFlag = submit ? "true" : "false"

        return """
        (function() {
            const el = document.querySelector('[data-ag-id="\(id)"]');
            if (!el) return JSON.stringify({ ok: false, error: 'Element not found: \(id)' });
            const textToType = \(escapedTextExpr);
            const shouldSubmit = \(submitFlag);

            el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'center' });
            el.focus();

            const tag = el.tagName.toLowerCase();
            if (el.isContentEditable) {
                el.innerText = textToType;
                el.dispatchEvent(new InputEvent('input', { bubbles: true, data: textToType, inputType: 'insertText' }));
                el.dispatchEvent(new Event('change', { bubbles: true }));
            } else {
                const proto = tag === 'textarea'
                    ? window.HTMLTextAreaElement.prototype
                    : window.HTMLInputElement.prototype;
                const descriptor = Object.getOwnPropertyDescriptor(proto, 'value');
                if (descriptor && descriptor.set) {
                    descriptor.set.call(el, textToType);
                } else {
                    el.value = textToType;
                }
                el.dispatchEvent(new Event('input', { bubbles: true }));
                el.dispatchEvent(new Event('change', { bubbles: true }));
            }

            if (shouldSubmit) {
                const keyOpts = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
                el.dispatchEvent(new KeyboardEvent('keydown', keyOpts));
                el.dispatchEvent(new KeyboardEvent('keypress', keyOpts));
                el.dispatchEvent(new KeyboardEvent('keyup', keyOpts));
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
