import {
    filtered,
    mergePatch,
    startPeeking,
    stopPeeking,
} from "/_twig/datastar-1.0.5.js";

const STORAGE_KEY = "twig:datastar-inspector:v1";
const MAX_EVENTS = 200;
const TAG_NAME = "twig-datastar-inspector";

function loadPrefs() {
    try {
        const raw = sessionStorage.getItem(STORAGE_KEY);
        if (!raw) return {};
        const parsed = JSON.parse(raw);
        return parsed && typeof parsed === "object" ? parsed : {};
    } catch {
        return {};
    }
}

function savePrefs(prefs) {
    try {
        sessionStorage.setItem(STORAGE_KEY, JSON.stringify(prefs));
    } catch {
        // Ignore storage quota or privacy-mode errors.
    }
}

function readSignalsSnapshot() {
    startPeeking();
    try {
        return filtered();
    } catch {
        return {};
    } finally {
        stopPeeking();
    }
}

function flattenSignals(obj, prefix = "", out = []) {
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) return out;
    const keys = Object.keys(obj).sort();
    for (const key of keys) {
        const path = prefix ? `${prefix}.${key}` : key;
        const value = obj[key];
        if (value && typeof value === "object" && !Array.isArray(value)) {
            const subKeys = Object.keys(value);
            if (subKeys.length === 0) {
                out.push({ path, value });
            } else {
                flattenSignals(value, path, out);
            }
        } else {
            out.push({ path, value });
        }
    }
    return out;
}

function setPathObject(path, value) {
    const parts = path.split(".");
    const root = {};
    let cur = root;
    for (let i = 0; i < parts.length - 1; i++) {
        cur[parts[i]] = {};
        cur = cur[parts[i]];
    }
    cur[parts[parts.length - 1]] = value;
    return root;
}

function describeElement(el) {
    if (!(el instanceof Element)) return "";
    let label = el.tagName.toLowerCase();
    if (el.id) label += `#${el.id}`;
    if (typeof el.className === "string" && el.className.trim()) {
        const classes = el.className.trim().split(/\s+/).slice(0, 2);
        if (classes.length) label += `.${classes.join(".")}`;
    }
    return label;
}

function formatTime(date) {
    const pad = (n, w = 2) => String(n).padStart(w, "0");
    return `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}.${pad(date.getMilliseconds(), 3)}`;
}

function formatValue(val) {
    if (typeof val === "string") return JSON.stringify(val);
    if (val === undefined) return "undefined";
    try {
        return JSON.stringify(val);
    } catch {
        return String(val);
    }
}

function truncate(text, max = 140) {
    if (text.length <= max) return text;
    return text.slice(0, max - 1) + "…";
}

function isLocalSignal(path) {
    return path.split(".").some((part) => part.startsWith("_"));
}

const STYLES = `
:host {
    all: initial;
    --bg: #ffffff;
    --bg-alt: #f4f4f5;
    --bg-hover: #eceef0;
    --ink: #18181b;
    --muted: #52525b;
    --line: #d4d4d8;
    --accent: #1d4ed8;
    --accent-bg: #eff6ff;
    --err: #b91c1c;
    --err-bg: #fef2f2;
    --ok: #15803d;
    --mono: ui-monospace, "SFMono-Regular", Consolas, monospace;
    --sans: system-ui, -apple-system, sans-serif;
    font-family: var(--sans);
    font-size: 12px;
    line-height: 1.45;
    color: var(--ink);
}
@media (prefers-color-scheme: dark) {
    :host {
        --bg: #18181b;
        --bg-alt: #222226;
        --bg-hover: #2c2c31;
        --ink: #f4f4f5;
        --muted: #a1a1aa;
        --line: #323238;
        --accent: #60a5fa;
        --accent-bg: #1e293b;
        --err: #f87171;
        --err-bg: #3b1a1a;
        --ok: #4ade80;
    }
}
*, *::before, *::after { box-sizing: border-box; }
button, input, select {
    font: inherit;
    color: inherit;
}
button { cursor: pointer; }
:focus-visible { outline: 2px solid var(--accent); outline-offset: 1px; }

.launcher {
    position: fixed;
    right: 12px;
    bottom: 12px;
    z-index: 2147483640;
    display: inline-flex;
    align-items: center;
    gap: 8px;
    padding: 6px 11px;
    border: 1px solid var(--line);
    border-radius: 5px;
    background: var(--bg);
    color: var(--ink);
    font-weight: 600;
    font-size: 12px;
    box-shadow: 0 2px 8px rgba(0, 0, 0, 0.14);
}
.launcher:hover { background: var(--bg-alt); }
.launcher.has-error { border-color: var(--err); color: var(--err); }
.launcher-count {
    font-family: var(--mono);
    font-size: 11px;
    color: var(--muted);
}
.launcher.has-error .launcher-count { color: var(--err); }

.panel {
    position: fixed;
    z-index: 2147483640;
    display: flex;
    flex-direction: column;
    background: var(--bg);
    border-top: 1px solid var(--line);
    box-shadow: 0 -2px 12px rgba(0, 0, 0, 0.12);
}
.panel.dock-bottom {
    left: 0;
    right: 0;
    bottom: 0;
    height: var(--panel-size, 300px);
    max-height: 85vh;
    min-height: 160px;
}
.panel.dock-right {
    top: 0;
    right: 0;
    bottom: 0;
    width: var(--panel-size, 420px);
    max-width: 90vw;
    min-width: 280px;
    border-top: 0;
    border-left: 1px solid var(--line);
    box-shadow: -2px 0 12px rgba(0, 0, 0, 0.12);
}
.hidden { display: none !important; }

.resizer {
    position: absolute;
    background: transparent;
}
.panel.dock-bottom .resizer {
    top: -3px;
    left: 0;
    right: 0;
    height: 6px;
    cursor: ns-resize;
}
.panel.dock-right .resizer {
    top: 0;
    bottom: 0;
    left: -3px;
    width: 6px;
    cursor: ew-resize;
}

.header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 0 10px;
    min-height: 34px;
    background: var(--bg-alt);
    border-bottom: 1px solid var(--line);
    flex: 0 0 auto;
}
.tabs { display: flex; align-items: stretch; gap: 2px; }
.tab {
    padding: 7px 10px;
    border: 0;
    border-bottom: 2px solid transparent;
    background: transparent;
    color: var(--muted);
    font-weight: 600;
}
.tab:hover { color: var(--ink); }
.tab[aria-selected="true"] {
    color: var(--accent);
    border-bottom-color: var(--accent);
}
.tab-badge {
    margin-left: 5px;
    font-family: var(--mono);
    font-size: 11px;
    color: var(--muted);
}
.tab-badge.err { color: var(--err); }

.header-actions { display: flex; align-items: center; gap: 4px; }
.tool-btn {
    padding: 3px 8px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: var(--bg);
    color: var(--ink);
    font-size: 11px;
    font-weight: 500;
}
.tool-btn:hover { background: var(--bg-hover); }

.subbar {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 8px;
    padding: 6px 10px;
    border-bottom: 1px solid var(--line);
    background: var(--bg);
    flex: 0 0 auto;
}
.filter-input {
    flex: 1 1 160px;
    min-width: 120px;
    padding: 4px 7px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: var(--bg);
    font-size: 12px;
}
.check-label {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    color: var(--muted);
    font-size: 11px;
    user-select: none;
}
.filter-select {
    padding: 3px 6px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: var(--bg);
    font-size: 11px;
}

.body {
    flex: 1 1 auto;
    overflow: auto;
    min-height: 0;
}

table {
    width: 100%;
    border-collapse: collapse;
    text-align: left;
}
th, td {
    padding: 5px 10px;
    border-bottom: 1px solid var(--line);
    vertical-align: middle;
}
thead th {
    position: sticky;
    top: 0;
    background: var(--bg-alt);
    color: var(--muted);
    font-size: 11px;
    font-weight: 600;
}
tbody tr:hover { background: var(--bg-hover); }

.mono { font-family: var(--mono); font-size: 11.5px; }
.sig-path {
    font-family: var(--mono);
    font-size: 11.5px;
    color: var(--ink);
    white-space: nowrap;
}
.sig-path.local { color: var(--muted); }
.sig-type {
    font-family: var(--mono);
    font-size: 11px;
    color: var(--muted);
    white-space: nowrap;
}
.sig-edit {
    width: 100%;
    min-width: 120px;
    padding: 2px 5px;
    border: 1px solid transparent;
    border-radius: 3px;
    background: transparent;
    font-family: var(--mono);
    font-size: 11.5px;
}
.sig-edit:hover { border-color: var(--line); background: var(--bg); }
.sig-edit:focus { border-color: var(--accent); background: var(--bg); outline: none; }
.sig-edit.invalid { border-color: var(--err); background: var(--err-bg); }
.sig-bool {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    font-family: var(--mono);
    font-size: 11.5px;
    cursor: pointer;
}

.patch-bar {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 6px 10px;
    border-top: 1px solid var(--line);
    background: var(--bg-alt);
    flex: 0 0 auto;
}
.patch-bar input {
    flex: 1 1 auto;
    padding: 4px 7px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: var(--bg);
    font-family: var(--mono);
    font-size: 11.5px;
}
.patch-status {
    font-size: 11px;
    color: var(--muted);
    white-space: nowrap;
}
.patch-status.err { color: var(--err); }

.event-row { cursor: pointer; }
.event-row.err { background: var(--err-bg); }
.event-kind {
    font-family: var(--mono);
    font-size: 11px;
    font-weight: 600;
    white-space: nowrap;
}
.event-kind.signal { color: var(--accent); }
.event-kind.patch { color: var(--ok); }
.event-kind.error { color: var(--err); }
.event-kind.fetch { color: var(--muted); }
.event-time {
    font-family: var(--mono);
    font-size: 11px;
    color: var(--muted);
    white-space: nowrap;
}
.event-detail {
    margin: 4px 0 0;
    padding: 6px 8px;
    border: 1px solid var(--line);
    border-radius: 4px;
    background: var(--bg-alt);
    font-family: var(--mono);
    font-size: 11px;
    white-space: pre-wrap;
    word-break: break-word;
    max-height: 180px;
    overflow: auto;
}

.el-row { cursor: pointer; }
.el-tag {
    font-family: var(--mono);
    font-size: 11.5px;
    font-weight: 600;
    color: var(--accent);
    white-space: nowrap;
}
.attr-list {
    display: flex;
    flex-wrap: wrap;
    gap: 4px 8px;
    font-family: var(--mono);
    font-size: 11px;
}
.attr-name { color: var(--ink); font-weight: 600; }
.attr-val { color: var(--muted); }

.empty {
    padding: 20px 12px;
    color: var(--muted);
    text-align: center;
}
`;

class TwigDatastarInspector extends HTMLElement {
    constructor() {
        super();
        const prefs = loadPrefs();
        this._open = Boolean(prefs.open);
        this._tab = prefs.tab || "signals";
        this._dock = prefs.dock === "right" ? "right" : "bottom";
        this._size = Number(prefs.size) || (this._dock === "right" ? 420 : 300);
        this._showLocal = prefs.showLocal !== false;
        this._signalFilter = "";
        this._eventFilter = "all";
        this._elementFilter = "";
        this._events = [];
        this._eventSeq = 0;
        this._errorCount = 0;
        this._expandedEventId = null;
        this._highlightEl = null;
        this._refreshScheduled = false;

        this._shadow = this.attachShadow({ mode: "open" });
        this._onSignalPatch = this._onSignalPatch.bind(this);
        this._onFetch = this._onFetch.bind(this);
        this._onKeyDown = this._onKeyDown.bind(this);
        this._onScrollOrResize = this._updateHighlightRect.bind(this);
    }

    connectedCallback() {
        this._build();
        document.addEventListener("datastar-signal-patch", this._onSignalPatch);
        document.addEventListener("datastar-fetch", this._onFetch);
        window.addEventListener("keydown", this._onKeyDown);
        window.addEventListener("scroll", this._onScrollOrResize, true);
        window.addEventListener("resize", this._onScrollOrResize);
        this._scheduleRefresh();
        // Catch initial data-signals / data-init set up after module evaluation.
        setTimeout(() => this._refresh(), 50);
    }

    disconnectedCallback() {
        document.removeEventListener("datastar-signal-patch", this._onSignalPatch);
        document.removeEventListener("datastar-fetch", this._onFetch);
        window.removeEventListener("keydown", this._onKeyDown);
        window.removeEventListener("scroll", this._onScrollOrResize, true);
        window.removeEventListener("resize", this._onScrollOrResize);
        this._clearHighlight();
    }

    _persist() {
        savePrefs({
            open: this._open,
            tab: this._tab,
            dock: this._dock,
            size: this._size,
            showLocal: this._showLocal,
        });
    }

    _onKeyDown(evt) {
        if (evt.altKey && !evt.ctrlKey && !evt.metaKey && evt.key.toLowerCase() === "d") {
            evt.preventDefault();
            this._setOpen(!this._open);
        }
    }

    _onSignalPatch(evt) {
        const patch = evt.detail;
        this._pushEvent({
            category: "signal",
            kind: "signal-patch",
            target: "",
            summary: truncate(formatValue(patch), 120),
            detail: JSON.stringify(patch, null, 2),
        });
        this._scheduleRefresh();
    }

    _onFetch(evt) {
        const { type, el, argsRaw } = evt.detail || {};
        let category = "fetch";
        let kind = `fetch:${type || "unknown"}`;
        let summary = "";
        let detail = "";

        if (type === "datastar-patch-elements") {
            category = "patch";
            kind = "patch:elements";
            const raw = argsRaw?.elements || "";
            const ids = [...raw.matchAll(/\bid="([^"]+)"/g)].map((m) => `#${m[1]}`);
            const mode = argsRaw?.mode ? ` (${argsRaw.mode})` : "";
            summary = ids.length ? `${ids.slice(0, 4).join(", ")}${mode}` : `${raw.length} chars${mode}`;
            detail = raw;
        } else if (type === "datastar-patch-signals") {
            category = "patch";
            kind = "patch:signals";
            const raw = argsRaw?.signals || "";
            summary = truncate(raw, 120);
            detail = raw;
        } else if (type === "error" || type === "retries-failed") {
            category = "error";
            this._errorCount += 1;
            summary = argsRaw ? formatValue(argsRaw) : type;
            detail = argsRaw ? JSON.stringify(argsRaw, null, 2) : type;
        } else {
            summary = argsRaw && Object.keys(argsRaw).length ? formatValue(argsRaw) : "";
            detail = argsRaw && Object.keys(argsRaw).length ? JSON.stringify(argsRaw, null, 2) : "";
        }

        this._pushEvent({
            category,
            kind,
            target: describeElement(el),
            summary,
            detail,
        });
        this._scheduleRefresh();
    }

    _pushEvent(entry) {
        this._eventSeq += 1;
        this._events.unshift({
            id: this._eventSeq,
            time: formatTime(new Date()),
            ...entry,
        });
        if (this._events.length > MAX_EVENTS) {
            this._events.length = MAX_EVENTS;
        }
    }

    _scheduleRefresh() {
        if (this._refreshScheduled) return;
        this._refreshScheduled = true;
        queueMicrotask(() => {
            this._refreshScheduled = false;
            this._refresh();
        });
    }

    _setOpen(open) {
        this._open = open;
        if (!open) this._clearHighlight();
        this._persist();
        this._syncChrome();
        this._refresh();
    }

    _setTab(tab) {
        this._tab = tab;
        this._clearHighlight();
        this._persist();
        this._syncChrome();
        this._refresh();
    }

    _toggleDock() {
        this._dock = this._dock === "bottom" ? "right" : "bottom";
        this._size = this._dock === "right" ? 420 : 300;
        this._persist();
        this._syncChrome();
    }

    _build() {
        const style = document.createElement("style");
        style.textContent = STYLES;

        const launcher = document.createElement("button");
        launcher.type = "button";
        launcher.className = "launcher";
        launcher.title = "Open Datastar Inspector (Alt+D)";
        launcher.innerHTML = `<span>Inspector</span><span class="launcher-count"></span>`;
        launcher.addEventListener("click", () => this._setOpen(true));

        const panel = document.createElement("section");
        panel.className = "panel";
        panel.setAttribute("aria-label", "Datastar Inspector");

        const resizer = document.createElement("div");
        resizer.className = "resizer";
        resizer.addEventListener("pointerdown", (evt) => this._startResize(evt));

        const header = document.createElement("header");
        header.className = "header";
        header.innerHTML = `
            <div class="tabs" role="tablist">
                <button type="button" class="tab" role="tab" data-tab="signals">Signals<span class="tab-badge" data-badge="signals"></span></button>
                <button type="button" class="tab" role="tab" data-tab="events">Events<span class="tab-badge" data-badge="events"></span></button>
                <button type="button" class="tab" role="tab" data-tab="elements">Elements<span class="tab-badge" data-badge="elements"></span></button>
            </div>
            <div class="header-actions">
                <button type="button" class="tool-btn" data-action="dock">Dock right</button>
                <button type="button" class="tool-btn" data-action="close" title="Close (Alt+D)">Close</button>
            </div>
        `;
        header.querySelectorAll(".tab").forEach((btn) => {
            btn.addEventListener("click", () => this._setTab(btn.dataset.tab));
        });
        header.querySelector('[data-action="dock"]').addEventListener("click", () => this._toggleDock());
        header.querySelector('[data-action="close"]').addEventListener("click", () => this._setOpen(false));

        const subbar = document.createElement("div");
        subbar.className = "subbar";

        const body = document.createElement("div");
        body.className = "body";

        const patchBar = document.createElement("form");
        patchBar.className = "patch-bar";
        patchBar.innerHTML = `
            <input type="text" name="patch" placeholder='Merge JSON patch, e.g. {"q": "webhook"}' aria-label="JSON signal patch" spellcheck="false" />
            <button type="submit" class="tool-btn">Patch</button>
            <button type="button" class="tool-btn" data-action="copy">Copy JSON</button>
            <span class="patch-status" role="status"></span>
        `;
        patchBar.addEventListener("submit", (evt) => {
            evt.preventDefault();
            const input = patchBar.elements.patch;
            const status = patchBar.querySelector(".patch-status");
            const raw = input.value.trim();
            if (!raw) return;
            try {
                const parsed = JSON.parse(raw);
                if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
                    throw new Error("Patch must be a JSON object");
                }
                mergePatch(parsed);
                input.value = "";
                status.textContent = "Applied";
                status.className = "patch-status";
            } catch (err) {
                status.textContent = err.message || "Invalid JSON";
                status.className = "patch-status err";
            }
        });
        patchBar.querySelector('[data-action="copy"]').addEventListener("click", async () => {
            const status = patchBar.querySelector(".patch-status");
            try {
                await navigator.clipboard.writeText(JSON.stringify(readSignalsSnapshot(), null, 2));
                status.textContent = "Copied";
                status.className = "patch-status";
            } catch {
                status.textContent = "Copy failed";
                status.className = "patch-status err";
            }
        });

        panel.append(resizer, header, subbar, body, patchBar);
        this._shadow.append(style, launcher, panel);

        this._els = {
            launcher,
            launcherCount: launcher.querySelector(".launcher-count"),
            panel,
            header,
            dockBtn: header.querySelector('[data-action="dock"]'),
            subbar,
            body,
            patchBar,
            badges: {
                signals: header.querySelector('[data-badge="signals"]'),
                events: header.querySelector('[data-badge="events"]'),
                elements: header.querySelector('[data-badge="elements"]'),
            },
        };

        this._syncChrome();
    }

    _startResize(evt) {
        evt.preventDefault();
        const isRight = this._dock === "right";
        const startPos = isRight ? evt.clientX : evt.clientY;
        const startSize = this._size;

        const onMove = (e) => {
            const delta = startPos - (isRight ? e.clientX : e.clientY);
            const min = isRight ? 280 : 160;
            const max = isRight ? window.innerWidth * 0.9 : window.innerHeight * 0.85;
            this._size = Math.round(Math.max(min, Math.min(max, startSize + delta)));
            this._els.panel.style.setProperty("--panel-size", `${this._size}px`);
        };
        const onUp = () => {
            window.removeEventListener("pointermove", onMove);
            window.removeEventListener("pointerup", onUp);
            this._persist();
        };
        window.addEventListener("pointermove", onMove);
        window.addEventListener("pointerup", onUp);
    }

    _syncChrome() {
        const { launcher, panel, header, dockBtn, patchBar } = this._els;
        launcher.classList.toggle("hidden", this._open);
        panel.classList.toggle("hidden", !this._open);
        panel.classList.toggle("dock-bottom", this._dock === "bottom");
        panel.classList.toggle("dock-right", this._dock === "right");
        panel.style.setProperty("--panel-size", `${this._size}px`);
        dockBtn.textContent = this._dock === "bottom" ? "Dock right" : "Dock bottom";
        patchBar.classList.toggle("hidden", this._tab !== "signals");

        header.querySelectorAll(".tab").forEach((btn) => {
            btn.setAttribute("aria-selected", btn.dataset.tab === this._tab ? "true" : "false");
        });
        this._renderSubbar();
    }

    _renderSubbar() {
        const { subbar } = this._els;
        subbar.innerHTML = "";

        if (this._tab === "signals") {
            const input = document.createElement("input");
            input.type = "search";
            input.className = "filter-input";
            input.placeholder = "Filter signals by path";
            input.value = this._signalFilter;
            input.addEventListener("input", () => {
                this._signalFilter = input.value;
                this._renderBody();
            });

            const label = document.createElement("label");
            label.className = "check-label";
            const check = document.createElement("input");
            check.type = "checkbox";
            check.checked = this._showLocal;
            check.addEventListener("change", () => {
                this._showLocal = check.checked;
                this._persist();
                this._renderBody();
            });
            label.append(check, "Local (_)");

            const refreshBtn = document.createElement("button");
            refreshBtn.type = "button";
            refreshBtn.className = "tool-btn";
            refreshBtn.textContent = "Refresh";
            refreshBtn.addEventListener("click", () => this._refresh());

            subbar.append(input, label, refreshBtn);
        } else if (this._tab === "events") {
            const select = document.createElement("select");
            select.className = "filter-select";
            select.setAttribute("aria-label", "Filter events");
            for (const [val, text] of [
                ["all", "All events"],
                ["signal", "Signal patches"],
                ["patch", "Element & signal streams"],
                ["fetch", "Fetch lifecycle"],
                ["error", "Errors"],
            ]) {
                const opt = document.createElement("option");
                opt.value = val;
                opt.textContent = text;
                opt.selected = this._eventFilter === val;
                select.append(opt);
            }
            select.addEventListener("change", () => {
                this._eventFilter = select.value;
                this._renderBody();
            });

            const clearBtn = document.createElement("button");
            clearBtn.type = "button";
            clearBtn.className = "tool-btn";
            clearBtn.textContent = "Clear";
            clearBtn.addEventListener("click", () => {
                this._events = [];
                this._errorCount = 0;
                this._expandedEventId = null;
                this._refresh();
            });

            subbar.append(select, clearBtn);
        } else {
            const input = document.createElement("input");
            input.type = "search";
            input.className = "filter-input";
            input.placeholder = "Filter elements or data-* attributes";
            input.value = this._elementFilter;
            input.addEventListener("input", () => {
                this._elementFilter = input.value;
                this._renderBody();
            });

            const refreshBtn = document.createElement("button");
            refreshBtn.type = "button";
            refreshBtn.className = "tool-btn";
            refreshBtn.textContent = "Refresh";
            refreshBtn.addEventListener("click", () => this._refresh());

            subbar.append(input, refreshBtn);
        }
    }

    _collectElements() {
        const results = [];
        const all = document.querySelectorAll("*");
        for (const el of all) {
            if (el === this || el.tagName.toLowerCase() === TAG_NAME) continue;
            const attrs = [];
            for (const attr of el.attributes) {
                if (attr.name.startsWith("data-")) {
                    attrs.push({ name: attr.name, value: attr.value });
                }
            }
            if (attrs.length > 0) {
                results.push({ el, label: describeElement(el), attrs });
            }
        }
        return results;
    }

    _refresh() {
        const signals = flattenSignals(readSignalsSnapshot());
        this._els.badges.signals.textContent = String(signals.length);
        this._els.badges.events.textContent = String(this._events.length);
        this._els.badges.events.classList.toggle("err", this._errorCount > 0);
        this._els.launcher.classList.toggle("has-error", this._errorCount > 0);
        this._els.launcherCount.textContent = this._errorCount > 0
            ? `${this._errorCount} err`
            : `${signals.length} sig`;

        if (!this._open) return;
        this._renderBody(signals);
    }

    _renderBody(cachedSignals) {
        const { body } = this._els;
        // Avoid clobbering an active inline signal edit in the Signals tab.
        if (this._tab === "signals" && this._shadow.activeElement?.classList?.contains("sig-edit")) {
            return;
        }
        body.innerHTML = "";

        if (this._tab === "signals") {
            this._renderSignals(cachedSignals || flattenSignals(readSignalsSnapshot()));
        } else if (this._tab === "events") {
            this._renderEvents();
        } else {
            this._renderElements();
        }
    }

    _renderSignals(allSignals) {
        const { body } = this._els;
        const needle = this._signalFilter.trim().toLowerCase();
        const rows = allSignals.filter((item) => {
            if (!this._showLocal && isLocalSignal(item.path)) return false;
            if (needle && !item.path.toLowerCase().includes(needle)) return false;
            return true;
        });

        if (rows.length === 0) {
            const empty = document.createElement("p");
            empty.className = "empty";
            empty.textContent = allSignals.length === 0 ? "No signals registered on this page." : "No matching signals.";
            body.append(empty);
            return;
        }

        const table = document.createElement("table");
        table.innerHTML = `<thead><tr><th>Signal</th><th>Type</th><th>Value</th></tr></thead><tbody></tbody>`;
        const tbody = table.querySelector("tbody");

        for (const item of rows) {
            const tr = document.createElement("tr");

            const tdPath = document.createElement("td");
            tdPath.className = isLocalSignal(item.path) ? "sig-path local" : "sig-path";
            tdPath.textContent = `$${item.path}`;

            const tdType = document.createElement("td");
            tdType.className = "sig-type";
            tdType.textContent = item.value === null
                ? "null"
                : Array.isArray(item.value)
                    ? `array[${item.value.length}]`
                    : typeof item.value;

            const tdVal = document.createElement("td");
            if (typeof item.value === "boolean") {
                const label = document.createElement("label");
                label.className = "sig-bool";
                const cb = document.createElement("input");
                cb.type = "checkbox";
                cb.checked = item.value;
                cb.addEventListener("change", () => {
                    mergePatch(setPathObject(item.path, cb.checked));
                });
                const text = document.createElement("span");
                text.textContent = String(item.value);
                label.append(cb, text);
                tdVal.append(label);
            } else {
                const input = document.createElement("input");
                input.type = "text";
                input.className = "sig-edit";
                input.spellcheck = false;
                input.value = typeof item.value === "string" ? item.value : formatValue(item.value);

                const commit = () => {
                    const raw = input.value;
                    let nextVal;
                    if (typeof item.value === "string") {
                        nextVal = raw;
                    } else if (typeof item.value === "number") {
                        const num = Number(raw);
                        if (raw.trim() === "" || Number.isNaN(num)) {
                            input.classList.add("invalid");
                            return;
                        }
                        nextVal = num;
                    } else {
                        try {
                            nextVal = JSON.parse(raw);
                        } catch {
                            input.classList.add("invalid");
                            return;
                        }
                    }
                    input.classList.remove("invalid");
                    mergePatch(setPathObject(item.path, nextVal));
                };

                input.addEventListener("keydown", (evt) => {
                    if (evt.key === "Enter") {
                        evt.preventDefault();
                        commit();
                        input.blur();
                    } else if (evt.key === "Escape") {
                        input.value = typeof item.value === "string" ? item.value : formatValue(item.value);
                        input.classList.remove("invalid");
                        input.blur();
                    }
                });
                input.addEventListener("blur", commit);
                tdVal.append(input);
            }

            tr.append(tdPath, tdType, tdVal);
            tbody.append(tr);
        }

        body.append(table);
    }

    _renderEvents() {
        const { body } = this._els;
        const rows = this._events.filter((e) => this._eventFilter === "all" || e.category === this._eventFilter);

        if (rows.length === 0) {
            const empty = document.createElement("p");
            empty.className = "empty";
            empty.textContent = "No Datastar events recorded yet.";
            body.append(empty);
            return;
        }

        const table = document.createElement("table");
        table.innerHTML = `<thead><tr><th>Time</th><th>Event</th><th>Target</th><th>Details</th></tr></thead><tbody></tbody>`;
        const tbody = table.querySelector("tbody");

        for (const ev of rows) {
            const tr = document.createElement("tr");
            tr.className = ev.category === "error" ? "event-row err" : "event-row";
            tr.addEventListener("click", () => {
                this._expandedEventId = this._expandedEventId === ev.id ? null : ev.id;
                this._renderBody();
            });

            const tdTime = document.createElement("td");
            tdTime.className = "event-time";
            tdTime.textContent = ev.time;

            const tdKind = document.createElement("td");
            tdKind.className = `event-kind ${ev.category}`;
            tdKind.textContent = ev.kind;

            const tdTarget = document.createElement("td");
            tdTarget.className = "mono";
            tdTarget.textContent = ev.target || "—";

            const tdDetail = document.createElement("td");
            tdDetail.className = "mono";
            tdDetail.textContent = ev.summary || "—";
            if (this._expandedEventId === ev.id && ev.detail) {
                const pre = document.createElement("pre");
                pre.className = "event-detail";
                pre.textContent = ev.detail;
                tdDetail.append(pre);
            }

            tr.append(tdTime, tdKind, tdTarget, tdDetail);
            tbody.append(tr);
        }

        body.append(table);
    }

    _renderElements() {
        const { body } = this._els;
        const all = this._collectElements();
        this._els.badges.elements.textContent = String(all.length);

        const needle = this._elementFilter.trim().toLowerCase();
        const rows = all.filter((entry) => {
            if (!needle) return true;
            if (entry.label.toLowerCase().includes(needle)) return true;
            return entry.attrs.some(
                (a) => a.name.toLowerCase().includes(needle) || a.value.toLowerCase().includes(needle)
            );
        });

        if (rows.length === 0) {
            const empty = document.createElement("p");
            empty.className = "empty";
            empty.textContent = "No elements with data-* attributes found.";
            body.append(empty);
            return;
        }

        const table = document.createElement("table");
        table.innerHTML = `<thead><tr><th>Element</th><th>Attributes</th></tr></thead><tbody></tbody>`;
        const tbody = table.querySelector("tbody");

        for (const entry of rows) {
            const tr = document.createElement("tr");
            tr.className = "el-row";
            tr.addEventListener("mouseenter", () => this._highlight(entry.el));
            tr.addEventListener("mouseleave", () => this._clearHighlight());
            tr.addEventListener("click", () => {
                entry.el.scrollIntoView({ behavior: "smooth", block: "center" });
                this._highlight(entry.el);
            });

            const tdEl = document.createElement("td");
            tdEl.className = "el-tag";
            tdEl.textContent = entry.label;

            const tdAttrs = document.createElement("td");
            const list = document.createElement("div");
            list.className = "attr-list";
            for (const attr of entry.attrs) {
                const span = document.createElement("span");
                const nameEl = document.createElement("span");
                nameEl.className = "attr-name";
                nameEl.textContent = attr.name;
                span.append(nameEl);
                if (attr.value !== "") {
                    const valEl = document.createElement("span");
                    valEl.className = "attr-val";
                    valEl.textContent = `=${truncate(attr.value, 60)}`;
                    span.append(valEl);
                }
                list.append(span);
            }
            tdAttrs.append(list);

            tr.append(tdEl, tdAttrs);
            tbody.append(tr);
        }

        body.append(table);
    }

    _highlight(target) {
        if (!(target instanceof Element)) return;
        this._highlightTarget = target;
        if (!this._highlightBox) {
            const box = document.createElement("div");
            box.style.cssText =
                "position:fixed;pointer-events:none;z-index:2147483639;border:2px solid #1d4ed8;background:rgba(29,78,216,0.12);border-radius:2px;";
            document.documentElement.append(box);
            this._highlightBox = box;
        }
        this._updateHighlightRect();
    }

    _updateHighlightRect() {
        if (!this._highlightBox || !this._highlightTarget) return;
        if (!this._highlightTarget.isConnected) {
            this._clearHighlight();
            return;
        }
        const rect = this._highlightTarget.getBoundingClientRect();
        this._highlightBox.style.left = `${rect.left}px`;
        this._highlightBox.style.top = `${rect.top}px`;
        this._highlightBox.style.width = `${rect.width}px`;
        this._highlightBox.style.height = `${rect.height}px`;
    }

    _clearHighlight() {
        this._highlightTarget = null;
        if (this._highlightBox) {
            this._highlightBox.remove();
            this._highlightBox = null;
        }
    }
}

if (!customElements.get(TAG_NAME)) {
    customElements.define(TAG_NAME, TwigDatastarInspector);
}

function mountInspector() {
    if (!document.body) return;
    if (!document.querySelector(TAG_NAME)) {
        document.body.append(document.createElement(TAG_NAME));
    }
}

if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", mountInspector, { once: true });
} else {
    mountInspector();
}
