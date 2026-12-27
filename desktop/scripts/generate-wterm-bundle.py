#!/usr/bin/env python3
"""Generate WTermBundle.swift from a local wterm build (zero runtime dependencies)."""
import base64
import pathlib
import re
import sys

import os

WTERM_ROOT = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else os.environ.get("WTERM_ROOT", "../wterm"))
OUT_SWIFT = pathlib.Path(__file__).resolve().parent.parent / "Sources" / "AetherFlashApp" / "WTermBundle.swift"

JS_FILES = [
    WTERM_ROOT / "packages/@wterm/core/dist/wasm-inline.js",
    WTERM_ROOT / "packages/@wterm/core/dist/wasm-bridge.js",
    WTERM_ROOT / "packages/@wterm/dom/dist/renderer.js",
    WTERM_ROOT / "packages/@wterm/dom/dist/input.js",
    WTERM_ROOT / "packages/@wterm/dom/dist/wterm.js",
]
CSS_FILE = WTERM_ROOT / "packages/@wterm/dom/src/terminal.css"


def strip_esm(src: str) -> str:
    src = re.sub(r"^\s*import\s+.*?;?\s*$", "", src, flags=re.MULTILINE)
    src = re.sub(r"^\s*export\s+(?=(class|const|let|var|function|async)\b)", "", src, flags=re.MULTILINE)
    src = re.sub(r"^\s*//# sourceMappingURL=.*$", "", src, flags=re.MULTILINE)
    return src.strip()


js_parts = [strip_esm(p.read_text(encoding="utf-8")) for p in JS_FILES]
# Use synchronous WebAssembly.Module/Instance so macOS 26.5 WKWebView never stalls
# an inline async WebAssembly.instantiate() promise before ptyReady fires.
js_parts = [
    part.replace(
        "const { instance } = await WebAssembly.instantiate(bytes);",
        "const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes));",
    )
    for part in js_parts
]
terminal_css = CSS_FILE.read_text(encoding="utf-8")

html = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<style>
{terminal_css}

html, body {{
  margin: 0;
  padding: 0;
  width: 100%;
  height: 100%;
  overflow: hidden;
  background: #141416;
  color: #e5e5ea;
  -webkit-font-smoothing: antialiased;
}}

@media (prefers-color-scheme: light) {{
  html, body {{
    background: #fafafa;
    color: #1d1d1f;
  }}
}}

#terminal {{
  width: 100%;
  height: 100%;
  box-sizing: border-box;
  border-radius: 0;
  box-shadow: none;
  padding: 8px 10px;
  overflow-x: hidden;
  overflow-y: auto;
  scrollbar-gutter: stable;
}}

#terminal::-webkit-scrollbar {{
  width: 8px;
}}

#terminal::-webkit-scrollbar-track {{
  background: transparent;
}}

#terminal::-webkit-scrollbar-thumb {{
  background: rgba(255, 255, 255, 0.22);
  border-radius: 4px;
  border: 2px solid transparent;
  background-clip: content-box;
}}

#terminal::-webkit-scrollbar-thumb:hover {{
  background: rgba(255, 255, 255, 0.42);
  border: 2px solid transparent;
  background-clip: content-box;
}}

@media (prefers-color-scheme: light) {{
  #terminal::-webkit-scrollbar-thumb {{
    background: rgba(0, 0, 0, 0.22);
    border: 2px solid transparent;
    background-clip: content-box;
  }}
  #terminal::-webkit-scrollbar-thumb:hover {{
    background: rgba(0, 0, 0, 0.42);
    border: 2px solid transparent;
    background-clip: content-box;
  }}
}}

.wterm {{
  --term-bg: #141416;
  --term-fg: #e5e5ea;
  --term-cursor: #fb923c;
  --term-font-family: "SF Mono", Menlo, Monaco, ui-monospace, monospace;
  --term-font-size: 11.5px;
  --term-line-height: 1.24;
  --term-row-height: 15px;
  width: 100%;
  height: 100%;
  border-radius: 0;
  box-shadow: none;
}}

@media (prefers-color-scheme: light) {{
  .wterm {{
    --term-bg: #fafafa;
    --term-fg: #1d1d1f;
    --term-cursor: #f97316;
    --term-color-0: #1d1d1f;
    --term-color-1: #d93025;
    --term-color-2: #188038;
    --term-color-3: #b06000;
    --term-color-4: #1a73e8;
    --term-color-5: #9334e6;
    --term-color-6: #007b83;
    --term-color-7: #5f6368;
  }}
}}
</style>
</head>
<body>
<div id="terminal"></div>
<script>
(function() {{
{chr(10).join(js_parts)}

const el = document.getElementById("terminal");
let term = null;
let termReady = false;
const pending = [];

function base64ToBytes(b64) {{
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}}

function post(name, payload) {{
  try {{
    window.webkit?.messageHandlers?.[name]?.postMessage(payload);
  }} catch (_) {{}}
}}

function fitTerminal() {{
  if (!termReady || !term) return;
  const width = el.clientWidth;
  const height = el.clientHeight;
  if (width < 40 || height < 30) return;
  const probe = document.createElement("span");
  probe.className = "term-cell";
  probe.textContent = "W";
  probe.style.position = "absolute";
  probe.style.visibility = "hidden";
  el.appendChild(probe);
  const charRect = probe.getBoundingClientRect();
  probe.remove();
  const cw = charRect.width || 6.9;
  const ch = parseFloat(getComputedStyle(el).getPropertyValue("--term-row-height")) || charRect.height || 15;
  const cs = getComputedStyle(el);
  const padX = (parseFloat(cs.paddingLeft) || 0) + (parseFloat(cs.paddingRight) || 0);
  const padY = (parseFloat(cs.paddingTop) || 0) + (parseFloat(cs.paddingBottom) || 0);
  const cols = Math.max(20, Math.min(256, Math.floor((width - padX) / cw)));
  const rows = Math.max(6, Math.min(120, Math.floor((height - padY) / ch)));
  if (cols !== term.cols || rows !== term.rows) {{
    term.resize(cols, rows);
  }}
}}

window.__flashTermWriteBase64 = function(b64) {{
  const bytes = base64ToBytes(b64);
  if (termReady && term) {{
    term.write(bytes);
    if (typeof term._doRender === "function") term._doRender();
  }} else {{
    pending.push(bytes);
  }}
}};

window.__flashTermFocus = function() {{
  if (termReady && term) {{
    fitTerminal();
    term.focus();
  }}
}};

window.__flashTermClear = function() {{
  if (termReady && term) term.write("\\x1b[2J\\x1b[H");
}};

window.addEventListener("error", (ev) => {{
  post("ptyError", String(ev.message || ev.error || "Unknown JS error"));
}});

(async () => {{
  const instance = new WTerm(el, {{
    cols: 100,
    rows: 30,
    autoResize: false,
    cursorBlink: true,
    onData: (data) => post("ptyInput", data),
    onResize: (cols, rows) => post("ptyResize", {{ cols, rows }}),
    onTitle: (title) => post("ptyTitle", title),
  }});
  await instance.init();
  term = instance;
  termReady = true;

  fitTerminal();
  const ro = new ResizeObserver(() => fitTerminal());
  ro.observe(el);

  for (const chunk of pending) term.write(chunk);
  pending.length = 0;
  post("ptyReady", {{ cols: term.cols, rows: term.rows }});
  term.focus();
}})().catch((err) => {{
  el.style.whiteSpace = "pre-wrap";
  el.style.padding = "16px";
  el.textContent = "Failed to initialize wterm: " + String(err);
  post("ptyError", String(err));
}});
}})();
</script>
</body>
</html>
"""

b64 = base64.b64encode(html.encode("utf-8")).decode("ascii")
chunks = [b64[i:i + 120] for i in range(0, len(b64), 120)]
swift_lines = [
    "// Generated from wterm (@wterm/core + @wterm/dom). Do not edit by hand.",
    "// Regenerate with: python3 aether-flash/desktop/scripts/generate-wterm-bundle.py",
    "import Foundation",
    "",
    "enum WTermBundle {",
    "    static let html: String = {",
    "        let base64 = [",
]
for c in chunks:
    swift_lines.append(f'            "{c}",')
swift_lines += [
    "        ].joined()",
    "        guard let data = Data(base64Encoded: base64),",
    "              let text = String(data: data, encoding: .utf8) else {",
    '            return "<html><body>Failed to decode embedded wterm bundle.</body></html>"',
    "        }",
    "        return text",
    "    }()",
    "}",
    "",
]

OUT_SWIFT.write_text("\n".join(swift_lines), encoding="utf-8")
print(f"Wrote {OUT_SWIFT} ({len(html)} bytes HTML -> {OUT_SWIFT.stat().st_size} bytes Swift)")
