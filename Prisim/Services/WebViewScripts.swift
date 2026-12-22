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
    static func snapshotScript(budget: Int, nodeBudget: Int = 400) -> String {
        return #"""
    (function(BUDGET, NODE_BUDGET) {
        const P = window.__prisim = window.__prisim || {};
        const A = P.agent = P.agent || {};
        if (!Array.isArray(A.refs)) A.refs = [null];
        if (!A.keys || typeof A.keys !== 'object') A.keys = {};
        if (A.url !== location.href || A.refs.length > 4000) { A.url = location.href; A.keys = {}; A.refs = [null]; }
        const vw = window.innerWidth, vh = window.innerHeight;
        const lines = [];
        const elements = [];
        const visual = [];
        const seenText = new Set();
        const farCount = { above: 0, below: 0 };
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
        // Per-snapshot layout cache: each element's computed style / bounding rect is read at most once.
        const STYLE_CACHE = new WeakMap(), RECT_CACHE = new WeakMap();
        function cs(el) {
            let s = STYLE_CACHE.get(el);
            if (!s) { s = el.ownerDocument.defaultView.getComputedStyle(el); STYLE_CACHE.set(el, s); }
            return s;
        }
        function bcr(el) {
            let r = RECT_CACHE.get(el);
            if (!r) { r = el.getBoundingClientRect(); RECT_CACHE.set(el, r); }
            return r;
        }
        const SPA_ROOT = '#root, #app, [data-reactroot], #__next';
        const CUSTOM_HOST = 'label, .ant-select, .ant-radio-wrapper, .ant-checkbox-wrapper, .mq-editable-field, .CodeMirror, .cm-editor, .monaco-editor';
        // Containers (landmarks, dialogs, groups) often carry tabindex for focus management; they're never "clickable".
        const STRUCTURAL = { form: 1, search: 1, region: 1, dialog: 1, alertdialog: 1, main: 1, navigation: 1, banner: 1,
            contentinfo: 1, complementary: 1, group: 1, toolbar: 1, tablist: 1, tabpanel: 1, menu: 1, menubar: 1,
            radiogroup: 1, list: 1, grid: 1, table: 1, feed: 1, document: 1, application: 1, presentation: 1, none: 1 };
        const STRUCTURAL_TAG = { FORM: 1, DIALOG: 1, MAIN: 1, NAV: 1, HEADER: 1, FOOTER: 1, ASIDE: 1, FIELDSET: 1 };
        const seenDocs = new Set([document]);
        // Ref ids handed out in this snapshot (id -> element), so two elements whose truncated paths collide
        // (deep, identically-shaped cards) never share one `[eN]`.
        const claimed = new Map();
        let muteText = 0;

        function pathOf(el) {
            const parts = [];
            let n = el, depth = 0;
            while (n && n.nodeType === 1 && depth < 12) {
                let idx = 0, sib = n;
                while ((sib = sib.previousElementSibling)) idx++;
                parts.push(n.tagName + idx);
                if (n.parentElement) n = n.parentElement;
                else {
                    const root = n.getRootNode && n.getRootNode();
                    n = root && root.host ? root.host : null;
                }
                depth++;
            }
            const frame = el.ownerDocument !== document ? 'f:' + (el.ownerDocument.title || 'frame') + ':' : '';
            return frame + parts.reverse().join('/');
        }
        function stableId(el, role, name) {
            const base = role + '|' + name + '|' + pathOf(el);
            let key = base;
            for (let k = 2; k < 64; k++) {
                const existing = A.keys[key];
                if (!existing) break;
                const owner = claimed.get(existing);
                if (!owner || owner === el) { A.refs[existing] = el; claimed.set(existing, el); return existing; }
                key = base + '#' + k;
            }
            const id = A.refs.length;
            claimed.set(id, el);
            A.refs.push(el);
            A.keys[key] = id;
            return id;
        }

        function rectInfo(el) {
            const rects = el.getClientRects();
            if (!rects.length) return null;
            const r = bcr(el);
            const far = r.top > vh * 2.5 ? 'below' : (r.bottom < -vh * 1.5 ? 'above' : '');
            return { w: r.width, h: r.height, inView: r.bottom > 0 && r.right > 0 && r.top < vh && r.left < vw, far: far };
        }
        // Custom-styled controls (opacity:0 native input under a visible label / Ant Design wrapper) stay visible
        // when their host wrapper has a non-zero box and opacity > 0.
        function customControlVisible(el, tag) {
            if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA') {
                const type = (el.type || '').toLowerCase();
                const custom = tag === 'INPUT' && (type === 'checkbox' || type === 'radio' || type === 'file' || type === 'range');
                let host = null;
                try { host = el.closest(CUSTOM_HOST); } catch (e) {}
                if (!host && el.labels && el.labels.length) host = el.labels[0];
                if (!custom && !host) return false;
                if (!host) host = el.parentElement;
                if (!host) return false;
                const hr = bcr(host);
                return hr.width > 0 && hr.height > 0 && parseFloat(cs(host).opacity) > 0;
            }
            // Editor wrappers (e.g. MathQuill `<span class="mq-textarea">` with opacity:0) hide the wrapper,
            // not just the inner textarea: recurse when the visible host box is non-zero.
            if (tag === 'SPAN' || tag === 'DIV') {
                let host = null;
                try { host = el.closest(CUSTOM_HOST); } catch (e) {}
                if (!host) return false;
                const hr = bcr(host);
                if (hr.width <= 0 || hr.height <= 0 || parseFloat(cs(host).opacity) <= 0) return false;
                try { return Boolean(el.querySelector('textarea, input:not([type=hidden])')); } catch (e) { return false; }
            }
            return false;
        }
        function hidden(el, tag) {
            if (el.hidden || el.getAttribute('aria-hidden') === 'true' || el.inert || el.hasAttribute('inert')) return true;
            const st = cs(el);
            if (st.visibility === 'hidden' || st.display === 'none') return true;
            return parseFloat(st.opacity) === 0 && !customControlVisible(el, tag);
        }
        function isOpacityZero(el) {
            return parseFloat(cs(el).opacity) === 0;
        }
        // The topmost visible modal dialog, if any: the snapshot is scoped to it so background controls don't eat
        // the budget.
        function activeModal() {
            let list = [];
            try { list = document.querySelectorAll('[aria-modal="true"][role="dialog"], [aria-modal="true"][role="alertdialog"], dialog[open]'); } catch (e) { return null; }
            let best = null, bestZ = -Infinity;
            for (let i = 0; i < list.length; i++) {
                const d = list[i];
                if (d.tagName === 'DIALOG' && d.getAttribute('aria-modal') !== 'true') {
                    // iOS 15.0–15.3 has no `:modal`: treat a bare `<dialog open>` as non-modal there (hiding the
                    // whole page behind a toast/popover is worse than an unscoped snapshot).
                    let modal = false;
                    try { modal = d.matches(':modal'); } catch (e) {}
                    if (!modal) continue;
                }
                let ok = true;
                for (let n = d; n && n.nodeType === 1; n = n.parentElement) { if (hidden(n, n.tagName)) { ok = false; break; } }
                if (!ok) continue;
                const r = bcr(d);
                if (r.width <= 0 || r.height <= 0) continue;
                const z = parseInt(cs(d).zIndex, 10);
                const zi = isNaN(z) ? 0 : z;
                if (zi >= bestZ) { best = d; bestZ = zi; }
            }
            return best;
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
        // A label's own text, without a wrapped <select>'s options or a <textarea>'s / input's contents.
        function labelText(label) {
            let s = '';
            (function rec(n) {
                for (let c = n.firstChild; c && s.length < 200; c = c.nextSibling) {
                    if (c.nodeType === 3) s += c.nodeValue;
                    else if (c.nodeType === 1 && !/^(SELECT|TEXTAREA|INPUT|OPTION|DATALIST|SCRIPT|STYLE)$/.test(c.tagName)) rec(c);
                }
            })(label);
            return s;
        }
        function accName(el, role, tag) {
            let n = clean(byIds(el, 'aria-labelledby')) || clean(el.getAttribute('aria-label'));
            if (n) return n;
            if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
                if (el.labels && el.labels.length) { n = clean(labelText(el.labels[0])); if (n) return n; }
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
            // SPA mount points carry delegated root listeners / tabindex; they are never the target.
            try { if (el.matches(SPA_ROOT)) return ''; } catch (e) {}
            if (el.hasAttribute('onclick')) return 'clickable';
            if (el.tabIndex >= 0 && el.hasAttribute('tabindex') && !STRUCTURAL[explicit] && !STRUCTURAL_TAG[tag]) return 'clickable';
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
            let isDisabled = el.disabled || el.getAttribute('aria-disabled') === 'true';
            try { isDisabled = isDisabled || el.matches(':disabled'); } catch (e) {}
            if (isDisabled) out.push('disabled');
            if (el.required || el.getAttribute('aria-required') === 'true') out.push('required');
            if (el.ownerDocument.activeElement === el) out.push('focused');
            if (role === 'link') {
                const href = el.getAttribute('href') || '';
                if (href && href[0] !== '#' && href.slice(0, 11).toLowerCase() !== 'javascript:') {
                    try {
                        // SVG <a>: `href` is an SVGAnimatedString; same-origin frames resolve against their own base.
                        const u = new URL(typeof el.href === 'string' ? el.href : href, el.baseURI || location.href);
                        out.push('→ ' + (u.host === location.host ? '' : u.host) + clean(u.pathname + u.search, 50));
                    } catch (e) {}
                }
            }
            return out.length ? ' ' + out.join(' ') : '';
        }

        // Text is gathered per block element and flushed as one `text "…"` line. Links inside running text stay in
        // it as `[eN] name` (so prose keeps its meaning and its refs); a block that is only links (nav bars, lists)
        // becomes one `[eN] link "…"` line per link instead.
        let textBuf = '', textBlock = null, textInView = false, textFar = '', plainChars = 0, textRefs = [];
        function flushText() {
            if (textRefs.length && plainChars < 3) {
                textRefs.forEach(r => lines.push(r));
            } else {
                const t = clean(textBuf, textRefs.length ? 320 : 160);
                if (t.length > 1) {
                    let far = textFar;
                    if (!far && textBlock) {
                        try {
                            const br = bcr(textBlock);
                            far = br.top > vh * 2.5 ? 'below' : (br.bottom < -vh * 1.5 ? 'above' : '');
                        } catch (e) {}
                    }
                    const dedupeKey = t.toLowerCase();
                    if (!textRefs.length && (seenText.has(dedupeKey) || far)) {
                        if (far) farCount[far]++;
                    } else {
                        if (!textRefs.length) seenText.add(dedupeKey);
                        const anyRefInView = textRefs.some(r => r.p === 0);
                        lines.push({ s: 'text "' + t + '"', p: textRefs.length ? (anyRefInView ? 0 : 2) : (textInView ? 3 : 4) });
                    }
                }
            }
            textBuf = ''; textBlock = null; textInView = false; textFar = ''; plainChars = 0; textRefs = [];
        }
        function blockOf(node) {
            let e = node.parentElement;
            while (e && INLINE[e.tagName]) e = e.parentElement;
            return e;
        }

        // A link joins the surrounding block's text (see `flushText`).
        function emitInlineLink(el, info) {
            if (info.far) { farCount[info.far]++; return; }
            const name = accName(el, 'link', 'A');
            const id = stableId(el, 'link', name);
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
            const id = stableId(el, role, name);
            if (name) labelled++;
            const line = '[e' + id + '] ' + role + (name ? ' "' + name.replace(/"/g, "'") + '"' : '') + stateOf(el, role, tag);
            lines.push({ s: line, p: info.inView ? 0 : 2 });
            elements.push({ id: id, role: role, name: name });
            return true;
        }

        let innerScroll = null;
        let innerScrollArea = 0;
        function trackInnerScroll(el, info) {
            if (!info || !info.inView) return;
            const st = cs(el);
            const oy = st.overflowY;
            if (oy !== 'auto' && oy !== 'scroll' && oy !== 'overlay') return;
            if (el.scrollHeight <= el.clientHeight + 1 || info.h < vh * 0.25) return;
            const area = info.w * info.h;
            if (area > innerScrollArea) {
                innerScrollArea = area;
                innerScroll = {
                    above: Math.max(0, Math.round(el.scrollTop)),
                    below: Math.max(0, Math.round(el.scrollHeight - el.clientHeight - el.scrollTop))
                };
            }
        }
        function walk(node, depth, frameLabel) {
            if (visited++ > MAX_NODES) return;
            if (node.nodeType === 3) {
                const v = node.nodeValue;
                if (muteText || !v || !/\S/.test(v)) return;
                const block = blockOf(node);
                if (block !== textBlock) { flushText(); textBlock = block; }
                textBuf += ' ' + v;
                plainChars += v.replace(/[\s|·•,;:\/()\[\]-]+/g, '').length;
                if (block) {
                    const r = bcr(block);
                    if (!textInView) textInView = r.bottom > 0 && r.top < vh;
                    if (!textFar) textFar = r.top > vh * 2.5 ? 'below' : (r.bottom < -vh * 1.5 ? 'above' : '');
                }
                return;
            }
            if (node.nodeType !== 1) {
                if (node.nodeType === 11) for (let c = node.firstChild; c; c = c.nextSibling) walk(c, depth, frameLabel);
                return;
            }
            const el = node, tag = el.tagName.toUpperCase();
            if (SKIP[tag]) return;
            if (hidden(el, tag)) return;
            // An opacity:0 editor wrapper (e.g. MathQuill .mq-textarea) inside a visible host: index only its own
            // <textarea>/<input> controls, text muted, so invisible helper text, links and buttons never leak
            // into the snapshot.
            if ((tag === 'SPAN' || tag === 'DIV') && isOpacityZero(el)) {
                let controls = [];
                try { controls = el.querySelectorAll('textarea, input:not([type=hidden])'); } catch (e) {}
                muteText++;
                try {
                    for (let i = 0; i < controls.length && i < 8; i++) {
                        const c = controls[i];
                        const blocked = c.parentElement && c.parentElement.closest('[hidden], [aria-hidden="true"], [inert]');
                        if (blocked && el.contains(blocked)) continue;
                        walk(c, depth + 1, frameLabel);
                    }
                } finally { muteText--; }
                return;
            }
            // A label's text is already its control's accessible name: don't emit it again, but still walk its
            // children so a nested <input>/<textarea>/<select> is found.
            if (tag === 'LABEL' && el.control) {
                muteText++;
                try { for (let c = el.firstElementChild; c; c = c.nextElementSibling) walk(c, depth + 1, frameLabel); }
                finally { muteText--; }
                return;
            }
            // A closed <details> only exposes its <summary>.
            if (tag === 'DETAILS' && !el.open) {
                for (let c = el.firstElementChild; c; c = c.nextElementSibling) if (c.tagName === 'SUMMARY') walk(c, depth + 1, frameLabel);
                return;
            }
            const info = rectInfo(el);
            if (info && el !== document.body && el !== document.documentElement && (tag === 'DIV' || tag === 'SECTION' || tag === 'MAIN' || tag === 'ASIDE' || tag === 'UL' || tag === 'OL')) {
                trackInnerScroll(el, info);
            }
            if (tag === 'IFRAME' || tag === 'FRAME') {
                let doc = null;
                try { doc = el.contentDocument; } catch (e) {}
                flushText();
                if (doc && doc.body && info && !seenDocs.has(doc)) {
                    seenDocs.add(doc);
                    lines.push({ s: 'frame "' + clean(el.title || el.name || (doc.title || ''), 40) + '"', p: 1 });
                    walk(doc.body, depth + 1, true);
                    flushText();
                }
                return;
            }
            if (tag === 'CANVAS' || tag === 'VIDEO' || tag === 'SVG') {
                if (muteText) return;
                if (info && info.far) { farCount[info.far]++; return; }
                const name = clean(el.getAttribute('aria-label')) || clean(byIds(el, 'aria-labelledby'));
                if (info && !name && info.w >= 120 && info.h >= 80) {
                    visual.push(tag.toLowerCase() + ' ' + Math.round(info.w) + 'x' + Math.round(info.h));
                    lines.push({ s: tag.toLowerCase() + ' (unlabelled ' + Math.round(info.w) + 'x' + Math.round(info.h) + ')', p: info.inView ? 1 : 4 });
                } else if (info && name) {
                    lines.push({ s: 'img "' + name + '"', p: 3 });
                }
                return;
            }
            if (!info && cs(el).display !== 'contents') return;
            const role = roleOf(el, tag);
            if (role === 'link' && info) { emitInlineLink(el, info); return; }
            if (role && info) {
                if (info.far) { farCount[info.far]++; return; }
                if (emit(el, role, tag, info, depth)) {
                    // Only leaf controls stop the walk.
                    if (tag === 'SELECT' || tag === 'INPUT' || tag === 'TEXTAREA' || (role === 'textbox' && el.isContentEditable)) return;
                    if (role !== 'listbox' && role !== 'combobox' && role !== 'clickable') {
                        // The control's name already covers its text: walk muted so nested controls are still found.
                        muteText++;
                        try {
                            if (el.shadowRoot) walk(el.shadowRoot, depth + 1, frameLabel);
                            else for (let c = el.firstElementChild; c; c = c.nextElementSibling) walk(c, depth + 1, frameLabel);
                        } finally { muteText--; }
                        return;
                    }
                }
            } else if (/^H[1-6]$/.test(tag) || (el.getAttribute('role') || '') === 'heading') {
                flushText();
                if (muteText) return;
                if (info && info.far) { farCount[info.far]++; return; }
                const lvl = /^H[1-6]$/.test(tag) ? tag[1] : (el.getAttribute('aria-level') || '2');
                const name = clean(el.textContent, 100);
                if (name) { lines.push({ s: 'heading(' + lvl + ') "' + name + '"', p: 1 }); labelled++; }
                return;
            } else if (tag === 'IMG' && info && info.w >= 40 && info.h >= 24) {
                if (muteText) return;
                if (info.far) { farCount[info.far]++; return; }
                const alt = clean(el.getAttribute('alt'));
                if (alt) lines.push({ s: 'img "' + alt + '"', p: info.inView ? 3 : 4 });
                return;
            }
            // Collapse generic single-child wrapper containers (they add depth but no lines).
            if (!role && !el.shadowRoot && tag !== 'SLOT') {
                let onlyChild = null, hasText = false, multiple = false;
                for (let c = el.firstChild; c; c = c.nextSibling) {
                    if (c.nodeType === 1) {
                        if (onlyChild) { multiple = true; break; }
                        onlyChild = c;
                    } else if (c.nodeType === 3 && /\S/.test(c.nodeValue || '')) { hasText = true; break; }
                }
                if (onlyChild && !multiple && !hasText) { walk(onlyChild, depth, frameLabel); return; }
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

        const modal = document.body ? activeModal() : null;
        if (modal) {
            const mName = clean(modal.getAttribute('aria-label')) || clean(byIds(modal, 'aria-labelledby'), 60);
            lines.push({ s: 'dialog' + (mName ? ' "' + mName.replace(/"/g, "'") + '"' : '') + ' (modal; background page hidden)', p: 0 });
            walk(modal, 1, false);
        } else if (document.body) walk(document.body, 0, false);
        flushText();

        // Budget: keep the most useful lines (by priority), then print them in document order.
        const order = lines.map((l, i) => i).sort((a, b) => lines[a].p - lines[b].p || a - b);
        const keep = new Set();
        let used = 0, dropped = 0, kept = 0;
        for (const i of order) {
            const cost = lines[i].s.length + 1;
            if (kept >= NODE_BUDGET || used + cost > BUDGET) { dropped++; continue; }
            used += cost; keep.add(i); kept++;
        }
        let tree = lines.filter((l, i) => keep.has(i)).map(l => l.s).join('\n');
        if (dropped) tree += '\n… (' + dropped + ' more nodes; scroll to see the rest)';
        if (farCount.below) tree += '\n… (' + farCount.below + ' more items below)';
        if (farCount.above) tree += '\n… (' + farCount.above + ' more items above)';

        // DOM-text fallback only when the tree has almost nothing labelled (canvas apps, visual widgets).
        let text = '';
        if (labelled < 3 && document.body) {
            text = String((modal || document.body).innerText || '').replace(/\n{3,}/g, '\n\n').trim().slice(0, Math.max(400, BUDGET - used));
        }
        const focused = document.activeElement && A.refs.indexOf(document.activeElement);
        return JSON.stringify({
            url: location.href,
            title: document.title || '',
            tree: tree,
            text: text,
            visual: visual.slice(0, 8),
            elements: elements.slice(0, Math.min(400, NODE_BUDGET)),
            scroll: { y: Math.round(window.scrollY), height: Math.round(document.documentElement.scrollHeight), viewport: vh,
                innerAbove: innerScroll ? innerScroll.above : 0, innerBelow: innerScroll ? innerScroll.below : 0 },
            focused: focused > 0 ? focused : undefined
        });
    })(\#(budget), \#(nodeBudget));
    """#
    }

    /// The element behind ref `eN` from the last snapshot (same document), as a JS expression.
    private static func refLookup(_ id: Int) -> String {
        "(function(){var P=window.__prisim,A=P&&P.agent,e=A&&A.refs[\(id)];return e&&e.isConnected?e:null;})()"
    }

    /// Shared JS for click/type: `findRef(node)` maps a DOM node to its snapshot ref, and `actionable(el)` runs the
    /// pre-flight (visible client rect, `:disabled` / `aria-disabled`, incl. `<fieldset disabled>`), scrolls the
    /// element to center, then hit-tests a 5-point viewport-clipped sample (center + 4 points inset 15% from the
    /// corners). Returns `{ x, y, view }` for the first unobstructed point, or `{ fail: <json> }`. Read-only: no
    /// overlays and no page-world globals.
    private static func actionabilityJS(id: Int) -> String {
        """
            function fail(code, message) { return JSON.stringify({ ok: false, code: code, error: code + ': ' + message }); }
            function findRef(node) {
                const A = window.__prisim && window.__prisim.agent;
                const refs = (A && A.refs) || [];
                let found = 0;
                // Innermost ref wins (a close button beats the dialog wrapper around it), whatever the ref order.
                for (let i = 1; i < refs.length; i++) {
                    const r = refs[i];
                    if (!r || !r.isConnected) continue;
                    if (r === node) { found = i; break; }
                    if (r.contains && r.contains(node) && (!found || refs[found].contains(r))) found = i;
                }
                if (!found && node && node.closest) {
                    const hit = node.closest('button,a,input,select,textarea,summary,[role],[onclick]');
                    if (hit) { for (let i = 1; i < refs.length; i++) { if (refs[i] === hit) { found = i; break; } } }
                }
                return found;
            }
            function within(a, node) {
                for (let n = node, k = 0; n && k < 64; k++) { if (n === a) return true; n = n.parentNode || n.host || null; }
                return false;
            }
            function hasBox(e) {
                const rs = e.getClientRects();
                for (let i = 0; i < rs.length; i++) if (rs[i].width > 0 && rs[i].height > 0) return true;
                return false;
            }
            function hitAt(doc, x, y) {
                let hit = null;
                try { hit = doc.elementFromPoint(x, y); } catch (e) { return null; }
                for (let k = 0; hit && hit.shadowRoot && k < 16; k++) {
                    let inner = null;
                    try { inner = hit.shadowRoot.elementFromPoint ? hit.shadowRoot.elementFromPoint(x, y) : null; } catch (e) {}
                    if (!inner || inner === hit) break;
                    hit = inner;
                }
                return hit;
            }
            const INTERACTIVE = 'a[href],button,input,select,textarea,summary,[onclick],[contenteditable],[tabindex]:not([tabindex="-1"]),'
                + '[role=button],[role=link],[role=checkbox],[role=radio],[role=switch],[role=tab],[role=menuitem],[role=option],'
                + '[role=combobox],[role=textbox],[role=searchbox],[role=slider]';
            function harmless(el, geo, hit) {
                if (hit === el || within(el, hit) || (geo !== el && within(geo, hit))) return true;
                const labels = el.labels ? Array.from(el.labels) : [];
                if (labels.some(function(l) { return within(l, hit); })) return true;
                try { const lab = hit.closest && hit.closest('label'); if (lab && lab.control === el) return true; } catch (e) {}
                const parent = el.parentElement;
                if (parent && hit !== parent && parent.contains(hit)) {
                    try { const ci = hit.closest(INTERACTIVE); if (ci && ci !== parent && parent.contains(ci)) return false; } catch (e) {}
                    const st = (hit.ownerDocument.defaultView || window).getComputedStyle(hit);
                    const bg = (st.backgroundColor || '').replace(/\\s+/g, '');
                    if (parseFloat(st.opacity) < 0.8 || bg === 'rgba(0,0,0,0)' || bg === 'transparent') return true;
                }
                return false;
            }
            function actionable(el) {
                let geo = el;
                if (!hasBox(el)) {
                    // A custom-styled native control (opacity:0 / 0×0 under its label or wrapper): aim at the host.
                    let host = null;
                    try { host = (el.labels && el.labels[0]) || el.closest('label, .ant-select, .ant-radio-wrapper, .ant-checkbox-wrapper, .mq-editable-field, .CodeMirror, .cm-editor, .monaco-editor'); } catch (e) {}
                    if (host && hasBox(host)) geo = host;
                    else return { fail: fail('not_visible', 'e\(id) has no visible box.') };
                }
                let disabled = el.disabled === true || el.getAttribute('aria-disabled') === 'true';
                try { disabled = disabled || el.matches(':disabled'); } catch (e) {}
                if (disabled) return { fail: fail('disabled', 'e\(id) is disabled.') };
                try { geo.scrollIntoView({ behavior: 'auto', block: 'center', inline: 'nearest' }); } catch (e) {}
                const doc = el.ownerDocument || document;
                const view = doc.defaultView || window;
                const vw = view.innerWidth || window.innerWidth;
                const vh = view.innerHeight || window.innerHeight;
                const r = geo.getBoundingClientRect();
                const left = Math.max(r.left, 0), right = Math.min(r.right, vw);
                const top = Math.max(r.top, 0), bottom = Math.min(r.bottom, vh);
                const w = right - left, h = bottom - top;
                if (!el.isConnected || w <= 0 || h <= 0) return { fail: fail('offscreen', 'e\(id) is not visible in the viewport.') };
                const pts = [[left + w / 2, top + h / 2],
                    [left + w * 0.15, top + h * 0.15], [right - w * 0.15, top + h * 0.15],
                    [left + w * 0.15, bottom - h * 0.15], [right - w * 0.15, bottom - h * 0.15]];
                let blocker = null;
                for (let i = 0; i < pts.length; i++) {
                    const hit = hitAt(doc, pts[i][0], pts[i][1]);
                    if (!hit) continue;
                    if (harmless(el, geo, hit)) return { x: pts[i][0], y: pts[i][1], view: view };
                    if (!blocker) blocker = hit;
                }
                if (!blocker) return { x: pts[0][0], y: pts[0][1], view: view };
                const hitId = findRef(blocker);
                return { fail: JSON.stringify({ ok: false, code: 'intercepted_by', intercepted_by: hitId || null,
                    error: hitId ? 'intercepted_by: [e' + hitId + ']' : 'intercepted_by: ' + describe(blocker) }) };
            }
            // `div#cookie-banner "We use cookies…"`: enough for the model to find the overlay's close/accept control.
            function describe(n) {
                let s = (n.tagName || 'unknown').toLowerCase();
                const nid = n.getAttribute && n.getAttribute('id');
                const cls = n.getAttribute && (n.getAttribute('class') || '').trim();
                if (nid) s += '#' + nid.slice(0, 32);
                else if (cls) s += '.' + cls.split(/\\s+/).slice(0, 2).join('.').slice(0, 40);
                let t = '';
                try { t = String((n.getAttribute && n.getAttribute('aria-label')) || n.innerText || n.textContent || ''); } catch (e) {}
                t = t.replace(/\\s+/g, ' ').trim().slice(0, 40).replace(/"/g, "'");
                return t ? s + ' "' + t + '"' : s;
            }
            // W3C order: pointerover -> pointerdown -> mousedown -> focus -> pointerup -> mouseup -> click. A page that
            // cancels mousedown (toolbar buttons keeping an editor's focus) skips focus unless `forceFocus` (typing).
            function pointerSequence(el, act, forceFocus) {
                const view = act.view;
                const base = { bubbles: true, cancelable: true, composed: true, view: view, clientX: act.x, clientY: act.y,
                    pointerId: 1, pointerType: 'mouse', isPrimary: true, button: 0 };
                function send(type, buttons) {
                    const o = Object.assign({}, base, { buttons: buttons });
                    try { return el.dispatchEvent(type.indexOf('pointer') === 0 ? new view.PointerEvent(type, o) : new view.MouseEvent(type, o)); }
                    catch (e) { return true; }
                }
                send('pointerover', 0);
                send('pointerdown', 1);
                const mdOk = send('mousedown', 1);
                if (forceFocus || mdOk) { try { el.focus({ preventScroll: true }); } catch (e) {} }
                send('pointerup', 0);
                send('mouseup', 0);
                try { el.click(); } catch (e) {}
            }
        """
    }

    /// Clicks element `eN`: scrolls it into view, focuses it and dispatches pointer/mouse events + `.click()`.
    /// With `preferNativeLinkNavigation` (iOS 27+, where WebKit no longer records `isTrusted == false` script clicks
    /// in `WKWebView.backForwardList`) a plain `<a href>` link isn't clicked: its URL is returned as `navigate`, and
    /// Swift loads it with `webView.load(_:)` so the user's Back history stays intact.
    static func clickScript(id: Int, preferNativeLinkNavigation: Bool = false) -> String {
        return """
        (function() {
            const el = \(refLookup(id));
        \(actionabilityJS(id: id))
            try {
            if (!el) return fail('not_found', 'element e\(id) was not found. Take a fresh look at the page.');
            if (el.disabled === true || el.getAttribute('aria-disabled') === 'true') return fail('disabled', 'e\(id) is disabled.');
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
            const act = actionable(el);
            if (act.fail) return act.fail;
            pointerSequence(el, act, false);
            return JSON.stringify({ ok: true });
            } catch (err) {
                return fail('js_error', String((err && (err.message || err)) || 'unknown click error').slice(0, 160));
            }
        })();
        """
    }

    /// Async body for `callAsyncJavaScript` (iOS 15.0+, `.defaultClient`). Unwraps a `<label>`/wrapper ref to its
    /// inner editable control, focuses it via the W3C pointer sequence, then types with verification:
    /// `<input>`/`<textarea>` use the native value setter + `beforeinput`/`input`/`change`, falling back to
    /// `select()` + `execCommand('insertText')` when a framework reverts the value; short combobox/autocomplete
    /// inputs get paced per-character key events; `contenteditable` walks a 3-tier ladder (Range +
    /// `execCommand` → synthetic `paste` → `innerText`), temporarily lifting WebKit `user-select: none`.
    /// Returns `{ ok, method, verified }` JSON.
    static func typeScript(id: Int, text: String, submit: Bool) -> String {
        let jsonTextData = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let jsonArrayStr = String(data: jsonTextData, encoding: .utf8) ?? "[\"\"]"
        let escapedTextExpr = "\(jsonArrayStr)[0]"
        let submitFlag = submit ? "true" : "false"

        return """
            const ref = \(refLookup(id));
        \(actionabilityJS(id: id))
            try {
            if (!ref) return fail('not_found', 'element e\(id) was not found. Take a fresh look at the page.');
            const textToType = \(escapedTextExpr);
            const shouldSubmit = \(submitFlag);
            const sleep = function(ms) { return new Promise(function(r) { setTimeout(r, ms); }); };
            const EDITABLE = 'input:not([type=hidden]), textarea, [contenteditable="true"], [contenteditable=""]';
            let el = ref;
            const refTag = (ref.tagName || '').toLowerCase();
            if (!(refTag === 'input' || refTag === 'textarea' || ref.isContentEditable)) {
                let inner = null;
                try { if (refTag === 'label' && ref.control) inner = ref.control; } catch (e) {}
                try { if (!inner && ref.querySelector) inner = ref.querySelector(EDITABLE) || ref.querySelector('select'); } catch (e) {}
                if (inner) el = inner;
            }
            if (el.disabled === true || el.getAttribute('aria-disabled') === 'true') return fail('disabled', 'e\(id) is disabled.');
            if (el.readOnly === true) return fail('readonly', 'e\(id) is read-only.');
            const doc = el.ownerDocument || document;
            const view = doc.defaultView || window;
            const tag = (el.tagName || '').toLowerCase();
            const isCE = el.isContentEditable === true;

            // Native <select>: pick the option whose label/value matches instead of writing text into it.
            if (tag === 'select') {
                const opts = Array.from(el.options || []);
                const want = textToType.trim().toLowerCase();
                const label = function(o) { return String(o.label || o.textContent || '').replace(/\\s+/g, ' ').trim(); };
                const pick = opts.find(function(o) { return label(o).toLowerCase() === want || String(o.value).toLowerCase() === want; })
                    || (want ? opts.find(function(o) { return label(o).toLowerCase().indexOf(want) !== -1; }) : null);
                if (!pick) {
                    return fail('no_match', 'no option "' + textToType.slice(0, 40) + '" in e\(id); options: '
                        + opts.slice(0, 12).map(label).filter(Boolean).join(' | ').slice(0, 300));
                }
                const sact = actionable(el);
                if (sact.fail) return sact.fail;
                try { el.focus({ preventScroll: true }); } catch (e) {}
                el.value = pick.value;
                try { el.dispatchEvent(new view.Event('input', { bubbles: true, composed: true })); } catch (e) {}
                try { el.dispatchEvent(new view.Event('change', { bubbles: true })); } catch (e) {}
                return JSON.stringify({ ok: true, method: 'select', verified: el.value === pick.value });
            }
            if (!(tag === 'input' || tag === 'textarea' || isCE)) {
                return fail('not_editable', 'e\(id) is a ' + tag + ' with no text field inside; click it first, then type into the field it opens.');
            }
            if (tag === 'input' && /^(checkbox|radio|submit|button|reset|image|file)$/.test((el.type || '').toLowerCase())) {
                return fail('not_editable', 'e\(id) is a ' + el.type + ' input; use click instead of type.');
            }

            const isMathQuill = !isCE && tag === 'textarea' && Boolean(el.closest && el.closest('.mq-editable-field'));
            const mqHost = isMathQuill ? el.closest('.mq-editable-field') : null;
            const codeHost = (!isCE && !isMathQuill && tag === 'textarea' && el.closest)
                ? el.closest('.CodeMirror, .monaco-editor') : null;
            const focusTarget = (isMathQuill && mqHost) ? mqHost : (codeHost || el);
            const act = actionable(focusTarget);
            if (act.fail) return act.fail;
            pointerSequence(focusTarget, act, true);
            if (isMathQuill || codeHost) { try { el.focus({ preventScroll: true }); } catch (e) {} }

            let restoreSelect = null;
            if (isCE) {
                // WebKit refuses to place a caret in `user-select: none` editables (common in custom composers).
                let cs = null;
                try { cs = view.getComputedStyle(el); } catch (e) {}
                if (cs && (cs.webkitUserSelect === 'none' || cs.userSelect === 'none')) {
                    const prevW = el.style.webkitUserSelect, prevU = el.style.userSelect;
                    el.style.webkitUserSelect = 'text';
                    el.style.userSelect = 'text';
                    restoreSelect = function() { el.style.webkitUserSelect = prevW; el.style.userSelect = prevU; };
                    try { el.focus({ preventScroll: true }); } catch (e) {}
                }
            }
            const isAutocomplete = !isCE && textToType.length <= 40 && (
                el.getAttribute('role') === 'combobox' || el.hasAttribute('aria-autocomplete') || el.hasAttribute('list'));
            const fire = function(type, init) {
                try {
                    const C = (type === 'beforeinput' || type === 'input') ? view.InputEvent : view.Event;
                    return el.dispatchEvent(new C(type, Object.assign({ bubbles: true, cancelable: type !== 'input', composed: true }, init || {})));
                } catch (e) { return true; }
            };
            const key = function(type, k) {
                const code = k === 'Enter' ? 13 : k.toUpperCase().charCodeAt(0);
                const opts = { key: k, code: k === 'Enter' ? 'Enter' : '', keyCode: code, which: code, charCode: type === 'keypress' ? code : 0,
                    bubbles: true, cancelable: true, composed: true };
                try { return el.dispatchEvent(new view.KeyboardEvent(type, opts)); } catch (e) { return true; }
            };
            let method = 'setter';
            let verified = false;
            try {
                if (!isCE) {
                    const proto = tag === 'textarea' ? view.HTMLTextAreaElement.prototype : view.HTMLInputElement.prototype;
                    const desc = Object.getOwnPropertyDescriptor(proto, 'value');
                    const setValue = function(v) { if (desc && desc.set) desc.set.call(el, v); else el.value = v; };
                    if (isMathQuill && mqHost) {
                        // MathQuill (DeltaMath, IXL, Desmos, etc.) ignores programmatic value writes and only
                        // accepts keystrokes on its hidden textarea inside `.mq-editable-field`.
                        method = 'mathquill_keys';
                        const mqText = function() {
                            const root = mqHost.querySelector('.mq-root-block');
                            return String((root ? root.textContent : mqHost.textContent) || '').replace(/\\s+/g, '');
                        };
                        const sendKey = function(type, key, code, keyCode) {
                            const kOpts = { key: key, code: code || '', keyCode: keyCode, which: keyCode,
                                charCode: type === 'keypress' ? keyCode : 0,
                                bubbles: true, cancelable: true, composed: true };
                            try { el.dispatchEvent(new view.KeyboardEvent(type, kOpts)); } catch (e) {}
                        };
                        try { el.focus({ preventScroll: true }); } catch (e) {}
                        await sleep(30);
                        // Clear existing MathQuill content first (End + Backspace) so retries replace instead of appending.
                        if (mqText().length > 0) {
                            sendKey('keydown', 'End', 'End', 35);
                            sendKey('keyup', 'End', 'End', 35);
                            for (let b = 0; b < 40 && mqText().length > 0; b++) {
                                sendKey('keydown', 'Backspace', 'Backspace', 8);
                                sendKey('keyup', 'Backspace', 'Backspace', 8);
                                await sleep(8);
                            }
                        }
                        for (let i = 0; i < textToType.length; i++) {
                            const ch = textToType[i];
                            const cc = ch.charCodeAt(0);
                            const prev = mqText();
                            // Try native editing insertion first (does not double-insert like keypress+insertText).
                            let inserted = false;
                            try { inserted = doc.execCommand('insertText', false, ch); } catch (e) {}
                            await sleep(15);
                            if (mqText() === prev) {
                                // MathQuill ignored execCommand for this key: fall back to keypress alone.
                                sendKey('keydown', ch, '', cc);
                                sendKey('keypress', ch, '', cc);
                                sendKey('keyup', ch, '', cc);
                                await sleep(15);
                                if (!inserted && mqText() === prev) {
                                    setValue(ch);
                                    fire('input', { inputType: 'insertText', data: ch });
                                }
                            }
                            await sleep(15);
                        }
                        await sleep(40);
                        const wantMQ = textToType.trim().replace(/\\s+/g, '').replace(/-/g, '−');
                        const gotMQ = mqText().replace(/-/g, '−');
                        verified = wantMQ !== '' && (gotMQ === wantMQ || gotMQ.indexOf(wantMQ) !== -1);
                    } else if (codeHost) {
                        // CodeMirror 5 & Monaco listen to editing commands on their hidden textarea, not value writes.
                        method = 'code_editor_insert';
                        const beforeCode = String(codeHost.textContent || '');
                        try { el.focus({ preventScroll: true }); } catch (e) {}
                        await sleep(25);
                        // Select the whole document first (each editor's own Select All key), so a retry replaces
                        // instead of appending. CodeMirror uses Cmd on Apple platforms; Monaco only on "Macintosh".
                        if (beforeCode.replace(/[\\s\\u200b]+/g, '') !== '') {
                            const isMonaco = !!(codeHost.classList && codeHost.classList.contains('monaco-editor'));
                            const useMeta = isMonaco ? /Macintosh/.test(navigator.userAgent || '')
                                : /Mac|iPhone|iPad|iPod/.test(navigator.platform || '');
                            const aOpts = { key: 'a', code: 'KeyA', keyCode: 65, which: 65, metaKey: useMeta, ctrlKey: !useMeta,
                                bubbles: true, cancelable: true, composed: true };
                            try { el.dispatchEvent(new view.KeyboardEvent('keydown', aOpts)); } catch (e) {}
                            try { el.dispatchEvent(new view.KeyboardEvent('keyup', aOpts)); } catch (e) {}
                            await sleep(30);
                        }
                        let inserted = false;
                        try { inserted = doc.execCommand('insertText', false, textToType); } catch (e) {}
                        await sleep(40);
                        verified = inserted || String(codeHost.textContent || '') !== beforeCode;
                    } else if (isAutocomplete) {
                        method = 'keys';
                        try { el.select(); } catch (e) {}
                        if (el.value !== '') {
                            let cleared = false;
                            try { cleared = doc.execCommand('delete'); } catch (e) {}
                            if (!cleared || el.value !== '') setValue('');
                            fire('input', { inputType: 'deleteContentBackward' });
                        }
                        for (let i = 0; i < textToType.length; i++) {
                            const ch = textToType[i];
                            key('keydown', ch);
                            key('keypress', ch);
                            let inserted = false;
                            try { inserted = doc.execCommand('insertText', false, ch); } catch (e) {}
                            if (!inserted) {
                                setValue((el.value || '') + ch);
                                fire('input', { inputType: 'insertText', data: ch });
                            }
                            key('keyup', ch);
                            await sleep(30);
                        }
                        fire('change');
                        verified = el.value === textToType;
                    }
                    if (!verified && !isMathQuill && !codeHost) {
                        if (method === 'keys') method = 'keys+setter';
                        fire('beforeinput', { inputType: 'insertText', data: textToType });
                        setValue(textToType);
                        fire('input', { inputType: 'insertText', data: textToType });
                        fire('change');
                        await sleep(50);
                        verified = el.value === textToType;
                        if (!verified) {
                            // A controlled component reverted the value: go through the editing pipeline instead.
                            method = 'execCommand';
                            try { el.select(); doc.execCommand('insertText', false, textToType); } catch (e) {}
                            await sleep(50);
                            verified = el.value === textToType;
                        }
                    }
                } else {
                    const ceText = function() { return (el.innerText || '').trim(); };
                    const before = ceText();
                    const want = textToType.trim();
                    const matches = function() { const t = ceText(); return t === want || (t !== before && want !== '' && t.indexOf(want) !== -1); };
                    const selectAll = function() {
                        const sel = view.getSelection();
                        if (!sel) return;
                        const range = doc.createRange();
                        const walker = doc.createTreeWalker(el, 4);
                        const first = walker.nextNode();
                        let last = first;
                        for (let n = first; n; n = walker.nextNode()) last = n;
                        if (first && last) { range.setStart(first, 0); range.setEnd(last, last.length); }
                        else { range.selectNodeContents(el); range.collapse(true); }
                        sel.removeAllRanges();
                        sel.addRange(range);
                    };
                    // Tier 1: native editing commands (Lexical, ProseMirror, Draft, Slate listen to beforeinput).
                    method = 'execCommand';
                    try { el.focus({ preventScroll: true }); selectAll(); } catch (e) {}
                    await sleep(0);
                    try {
                        if (before !== '') doc.execCommand('delete');
                        doc.execCommand('insertText', false, textToType);
                    } catch (e) {}
                    await sleep(50);
                    verified = matches();
                    // Tier 2: synthetic paste carrying a DataTransfer.
                    if (!verified) {
                        method = 'paste';
                        try {
                            selectAll();
                            const dt = new view.DataTransfer();
                            dt.setData('text/plain', textToType);
                            el.dispatchEvent(new view.ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true }));
                        } catch (e) {}
                        await sleep(50);
                        verified = matches();
                    }
                    // Tier 3: direct DOM write + InputEvent so framework listeners still see a change.
                    if (!verified) {
                        method = 'innerText';
                        fire('beforeinput', { inputType: 'insertText', data: textToType });
                        el.innerText = textToType;
                        fire('input', { inputType: 'insertText', data: textToType });
                        await sleep(0);
                        verified = matches();
                    }
                }
            } finally {
                if (restoreSelect) restoreSelect();
            }

            if (shouldSubmit) {
                const enterOk = key('keydown', 'Enter');
                key('keypress', 'Enter');
                key('keyup', 'Enter');
                // A cancelled Enter keydown means the page handled submission itself; don't submit twice.
                const form = enterOk && el.isConnected ? (el.form || (el.closest && el.closest('form'))) : null;
                if (form) {
                    // Prototype methods: `<input name="submit">` shadows `form.submit` (a classic "is not a function").
                    const FP = view.HTMLFormElement && view.HTMLFormElement.prototype;
                    const nativeSubmit = function() { try { (FP && FP.submit ? FP.submit : form.submit).call(form); } catch (e) {} };
                    let btn = null;
                    try { btn = form.querySelector('button[type=submit], button:not([type]), input[type=submit], input[type=image]'); } catch (e) {}
                    if (btn && btn.disabled) {
                        // Like a real Enter: a disabled default button blocks implicit submission.
                    } else if (FP && typeof FP.requestSubmit === 'function') {
                        try { FP.requestSubmit.call(form, btn || undefined); } catch (e) { nativeSubmit(); }
                    } else if (btn) {
                        // iOS 15.0–15.x: no requestSubmit. Clicking the default button runs its handlers and the
                        // native submit (validation, submitter name/value) exactly like a real Enter.
                        try { btn.click(); } catch (e) { nativeSubmit(); }
                    } else if (form.dispatchEvent(new view.Event('submit', { bubbles: true, cancelable: true }))) {
                        nativeSubmit();
                    }
                }
            } else if (!isAutocomplete && el.getAttribute('aria-expanded') !== 'true') {
                try { el.blur(); } catch (e) {}
            }

            return JSON.stringify({ ok: true, method: method, verified: verified });
            } catch (err) {
                return fail('js_error', String((err && (err.message || err)) || 'unknown typing error').slice(0, 160));
            }
        """
    }

    /// Async body for `callAsyncJavaScript`: scrolls ~70% of the viewport (capped at 85% of the chosen container)
    /// in the first scrollable target of a 4-tier cascade — (1) up to 10 ancestors of ref `eN` (crossing shadow
    /// hosts), (2) `window` when no ref and the document can scroll, (3) up to 10 ancestors of the focused element
    /// and of the elements at viewport center (containers showing >= 25% of the viewport), (4) the largest visible scrollable container. Measures before/after
    /// and returns `{ ok, target, tier, scrolled, remaining, at_boundary }` JSON.
    static func scrollScript(direction: String, id: Int? = nil) -> String {
        let down = direction.lowercased() == "up" ? "false" : "true"
        let hasExplicitId = (id ?? 0) > 0
        let targetExpr = hasExplicitId ? refLookup(id ?? 0) : "null"
        return """
            function fail(code, message) { return JSON.stringify({ ok: false, code: code, error: code + ': ' + message }); }
            try {
            const down = \(down);
            const hasExplicitId = \(hasExplicitId ? "true" : "false");
            const targetEl = \(targetExpr);
            if (hasExplicitId && !targetEl) {
                return fail('not_found', 'scroll target e\(id ?? 0) was not found. Take a fresh look at the page.');
            }
            const vw = window.innerWidth, vh = window.innerHeight;
            const requested = Math.round(vh * 0.7);
            const se = document.scrollingElement || document.documentElement;
            // `html { overflow: hidden } body { overflow: auto; height: 100% }` makes <body> its own scroller
            // (window.scrollY stays 0), so it's only a "root" when its overflow propagates to the viewport.
            let bodyScrolls = false;
            try {
                bodyScrolls = !!document.body && se !== document.body
                    && window.getComputedStyle(document.documentElement).overflowY !== 'visible';
            } catch (e) {}
            const isRoot = function(n) { return n === se || n === document.documentElement || (n === document.body && !bodyScrolls); };
            const parentOf = function(n) { return n.parentElement || (n.parentNode && n.parentNode.host) || null; };
            const scrollableY = function(n) {
                if (!n || n.nodeType !== 1 || isRoot(n)) return false;
                let st = null;
                try { st = (n.ownerDocument.defaultView || window).getComputedStyle(n); } catch (e) { return false; }
                const oy = st.overflowY;
                return (oy === 'auto' || oy === 'scroll' || oy === 'overlay') && n.scrollHeight > n.clientHeight + 1;
            };
            const canMove = function(n) { return down ? n.scrollTop + n.clientHeight < n.scrollHeight - 1 : n.scrollTop > 0; };
            // Fallback tiers only take a container showing >= 25% of the viewport (the snapshot's InnerScroll
            // threshold): a small card / code-block scroller under the viewport center is not "the page".
            const bigEnough = function(n) {
                try { const r = n.getBoundingClientRect(); return Math.min(r.bottom, vh) - Math.max(r.top, 0) >= vh * 0.25; }
                catch (e) { return false; }
            };
            const ancestorScroller = function(start, needSize) {
                for (let n = start, k = 0; n && k < 10; k++, n = parentOf(n)) {
                    if (scrollableY(n) && canMove(n) && (!needSize || bigEnough(n))) return n;
                }
                return null;
            };
            const docCanScroll = down ? window.scrollY + vh < se.scrollHeight - 1 : window.scrollY > 0;
            let target = null, tier = 0;
            if (targetEl) { target = ancestorScroller(targetEl); if (target) tier = 1; }
            if (!target && !targetEl && docCanScroll) { target = window; tier = 2; }
            if (!target) {
                const ae = document.activeElement;
                if (ae && !isRoot(ae)) target = ancestorScroller(ae, true);
                if (!target) {
                    let hits = [];
                    try { hits = document.elementsFromPoint(vw / 2, vh / 2) || []; } catch (e) {}
                    for (let i = 0; i < hits.length && i < 8 && !target; i++) target = ancestorScroller(hits[i], true);
                }
                if (target) tier = 3;
            }
            if (!target) {
                let best = null, bestArea = 0;
                const all = document.body ? document.body.getElementsByTagName('*') : [];
                for (let i = 0; i < all.length && i < 5000; i++) {
                    const n = all[i];
                    if (n.scrollHeight <= n.clientHeight + 1 || !scrollableY(n)) continue;
                    const r = n.getBoundingClientRect();
                    const h = Math.min(r.bottom, vh) - Math.max(r.top, 0);
                    const w = Math.min(r.right, vw) - Math.max(r.left, 0);
                    if (w <= 0 || h < vh * 0.4) continue;
                    if (w * h > bestArea) { bestArea = w * h; best = n; }
                }
                if (best) { target = best; tier = 4; }
            }
            if (!target) { target = window; tier = 2; }
            const isWin = target === window;
            // Fast-exit when the selected scroller is already at the requested boundary (avoids a multi-second wait).
            const alreadyAtEdge = isWin ? !docCanScroll : !canMove(target);
            if (alreadyAtEdge) {
                const endEdge = isWin ? (window.scrollY || se.scrollTop || 0) : target.scrollTop;
                const maxEdge = isWin ? Math.max(0, se.scrollHeight - vh) : Math.max(0, target.scrollHeight - target.clientHeight);
                const remEdge = Math.max(0, Math.round(down ? maxEdge - endEdge : endEdge));
                return JSON.stringify({ ok: true, target: isWin ? 'window' : 'container', tier: tier,
                    scrolled: 0, remaining: remEdge, at_boundary: true });
            }
            const pos = function() { return isWin ? (window.scrollY || se.scrollTop || 0) : target.scrollTop; };
            const height = isWin ? vh : target.clientHeight;
            const step = Math.max(1, Math.round(Math.min(requested, height * 0.85))) * (down ? 1 : -1);
            const start = pos();
            try { (isWin ? window : target).scrollBy({ top: step, behavior: 'smooth' }); }
            catch (e) { if (isWin) window.scrollTo(0, start + step); else target.scrollTop = start + step; }
            // Wait for smooth scrolling to settle (~600 ms max), or exit quickly if the scroller didn't budge.
            let last = pos(), stable = 0, stuckTicks = 0;
            for (let t = 0; t < 12 && stable < 2 && stuckTicks < 3; t++) {
                await new Promise(function(r) { setTimeout(r, 50); });
                const p = pos();
                if (p === start) { stuckTicks++; }
                else if (p === last) { stable++; }
                else { stable = 0; stuckTicks = 0; }
                last = p;
            }
            const end = pos();
            const scrolled = Math.round(Math.abs(end - start));
            const max = isWin ? Math.max(0, se.scrollHeight - vh) : Math.max(0, target.scrollHeight - target.clientHeight);
            const remaining = Math.max(0, Math.round(down ? max - end : end));
            return JSON.stringify({ ok: true, target: isWin ? 'window' : 'container', tier: tier,
                scrolled: scrolled, remaining: remaining, at_boundary: scrolled < 1 });
            } catch (err) {
                return fail('js_error', String((err && (err.message || err)) || 'unknown scroll error').slice(0, 160));
            }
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

    /// Read-only clean article/table text extractor for 1-turn Q&A. Runs in `.defaultClient`; returns no
    /// `[eN]` controls or DOM refs, and never patches network APIs.
    static func readableContentScript(budget: Int) -> String {
        return #"""
    (function(BUDGET) {
        try {
            const root = document.querySelector('article') || document.querySelector('main')
                || document.querySelector('[role="main"]') || document.body;
            const out = [];
            const seen = new Set();
            let used = 0;
            const SKIP = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, NAV: 1, HEADER: 1, FOOTER: 1, ASIDE: 1,
                FORM: 1, SELECT: 1, BUTTON: 1, INPUT: 1, TEXTAREA: 1, SVG: 1, CANVAS: 1, IFRAME: 1 };
            function push(line) {
                const t = String(line || '').replace(/[ \t]+/g, ' ').trim();
                if (!t || seen.has(t)) return false;
                if (used + t.length + 1 > BUDGET) return false;
                seen.add(t);
                used += t.length + 1;
                out.push(t);
                return true;
            }
            function visible(el) {
                const st = getComputedStyle(el);
                return st.display !== 'none' && st.visibility !== 'hidden' && parseFloat(st.opacity) !== 0;
            }
            function walk(el, depth) {
                if (!el || depth > 24 || used >= BUDGET) return;
                if (el.hidden || (el.getAttribute && el.getAttribute('aria-hidden') === 'true')) return;
                const tag = el.tagName ? el.tagName.toUpperCase() : '';
                if (SKIP[tag]) return;
                if (!visible(el)) return;
                if (tag === 'TABLE') {
                    const rows = el.querySelectorAll('tr');
                    for (const row of rows) {
                        if (used >= BUDGET) break;
                        const cells = [];
                        const cs = row.querySelectorAll('th,td');
                        for (const c of cs) {
                            const t = (c.innerText || c.textContent || '').replace(/\s+/g, ' ').trim();
                            if (t) cells.push(t.slice(0, 160));
                        }
                        if (cells.length) push(cells.join(' | '));
                    }
                    return;
                }
                if (/^H[1-3]$/.test(tag)) {
                    const t = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
                    if (t) push((tag === 'H1' ? '# ' : '## ') + t.slice(0, 200));
                    return;
                }
                if (tag === 'P' || tag === 'LI' || tag === 'BLOCKQUOTE' || tag === 'PRE') {
                    const t = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
                    if (t.length >= 2) push((tag === 'LI' ? '- ' : '') + t.slice(0, 1200));
                    return;
                }
                if (!el.firstElementChild) {
                    const t = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
                    if (t.length >= 20) push(t.slice(0, 1200));
                    return;
                }
                for (let c = el.firstElementChild; c; c = c.nextElementSibling) walk(c, depth + 1);
            }
            if (root) walk(root, 0);
            if (out.join('\n').length < 120 && root) {
                const fallback = String(root.innerText || '').replace(/\n{3,}/g, '\n\n').replace(/[ \t]+/g, ' ').trim();
                if (fallback) push(fallback.slice(0, BUDGET));
            }
            return JSON.stringify({ title: document.title || '', url: location.href, text: out.join('\n') });
        } catch (e) {
            return JSON.stringify({ title: document.title || '', url: location.href, text: '', error: String((e && e.message) || e) });
        }
    })(\#(budget));
    """#
    }
}
