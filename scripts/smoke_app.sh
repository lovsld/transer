#!/bin/bash
# S4 B7: end-to-end smoke test of the PACKAGED .app (S4 acceptance).
#
#   ./scripts/smoke_app.sh [path/to/NotchDrop.app]     (default: build/NotchDrop.app)
#
# What it proves, against the bundle ONLY (no dev venv, no repo checkout):
#   1. the bundled interpreter and the bundled dependencies are what run —
#      sys.executable and markitdown.__file__ must both be inside the .app;
#   2. txt, html, docx, xlsx, pptx and pdf actually convert through the
#      engine's own router (notch_engine.registry — the same entry the
#      server uses), each sample carrying a marker the output must contain;
#   3. after the conversions, `codesign --verify --deep --strict` still
#      passes (Python must not have written caches into the bundle — the
#      run sets PYTHONDONTWRITEBYTECODE=1, same as the app does).
#
# Minimal PATH: launchd's default plus the two directories the app itself
# adds to the engine (S4 B4) — that is what a Finder-launched app really
# sees. PDF goes through poppler's pdftotext: when poppler is not installed
# the converter raises a readable "poppler missing" error — per PLAN that
# is NOT a failure, the line is printed as 未测 and the smoke still passes.
#
# Exit: 0 = all formats OK/未测 and the signature verifies; 1 otherwise.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP="${1:-$ROOT/build/NotchDrop.app}"

if [ ! -d "$APP" ]; then
  echo "error: $APP not found — run scripts/build_app.sh first." >&2
  exit 1
fi
PY="$APP/Contents/Resources/python/bin/python3"
if [ ! -x "$PY" ]; then
  echo "error: bundled python missing at $PY — the bundle is incomplete." >&2
  exit 1
fi

TMP=$(mktemp -d /tmp/notchdrop-smoke.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home"

SMOKE_PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

echo "== smoke app:   $APP"
echo "== bundled py:  $PY"
echo "== minimal PATH: $SMOKE_PATH"

CONV_RC=0
env -i PATH="$SMOKE_PATH" HOME="$TMP/home" PYTHONDONTWRITEBYTECODE=1 \
  NOTCH_SMOKE_APP="$APP" NOTCH_SMOKE_TMP="$TMP" \
  "$PY" - <<'PY' || CONV_RC=$?
import os
import sys
import zipfile

app = os.environ["NOTCH_SMOKE_APP"]
tmp = os.environ["NOTCH_SMOKE_TMP"]
engine = os.path.join(app, "Contents", "Resources", "engine")
vendor = os.path.join(engine, "_vendor")
sys.path.insert(0, vendor)
sys.path.insert(0, engine)

# --- 1. the bundle really is what runs -------------------------------------
exe = sys.executable
import markitdown  # noqa: E402
md_file = markitdown.__file__
ok_exe = exe.startswith(app + os.sep) or exe == app
ok_md = md_file.startswith(app + os.sep) or md_file == app
print(f"sys.executable      = {exe}   (inside app: {ok_exe})")
print(f"markitdown.__file__ = {md_file}   (inside app: {ok_md})")
if not (ok_exe and ok_md):
    print("FAIL: the run is not using the bundled python/dependencies")
    sys.exit(1)

# --- 2. sample files, each with a marker -----------------------------------
def w(name, data):
    p = os.path.join(tmp, name)
    mode = "wb" if isinstance(data, bytes) else "w"
    with open(p, mode) as f:
        f.write(data)
    return p

w("sample.txt", "SMOKE-TXT hello plain text\n")
w("sample.html", "<html><body><h1>SMOKE-HTML</h1><p>hello html</p></body></html>")

# docx: a minimal but valid Office package (mammoth reads it).
docx = os.path.join(tmp, "sample.docx")
with zipfile.ZipFile(docx, "w") as z:
    z.writestr("[Content_Types].xml",
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
        '</Types>')
    z.writestr("_rels/.rels",
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
        '</Relationships>')
    z.writestr("word/document.xml",
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        '<w:body><w:p><w:r><w:t>SMOKE-DOCX hello word</w:t></w:r></w:p></w:body>'
        '</w:document>')

# xlsx / pptx: written by the vendored libraries themselves.
from openpyxl import Workbook  # noqa: E402
wb = Workbook()
wb.active["A1"] = "SMOKE-XLSX hello spreadsheet"
wb.save(os.path.join(tmp, "sample.xlsx"))

from pptx import Presentation  # noqa: E402
from pptx.util import Inches  # noqa: E402
prs = Presentation()
slide = prs.slides.add_slide(prs.slide_layouts[5])
tb = slide.shapes.add_textbox(Inches(1), Inches(1), Inches(6), Inches(1))
tb.text_frame.text = "SMOKE-PPTX hello slides"
prs.save(os.path.join(tmp, "sample.pptx"))

# pdf: hand-built with a correct xref so pdftotext can read it.
def make_pdf(path, text):
    stream = f"BT /F1 24 Tf 72 720 Td ({text}) Tj ET".encode()
    objs = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
        b"/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        b"<< /Length " + str(len(stream)).encode() + b" >>\nstream\n"
        + stream + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets = []
    for i, o in enumerate(objs, 1):
        offsets.append(len(out))
        out += f"{i} 0 obj\n".encode() + o + b"\nendobj\n"
    xref_at = len(out)
    out += f"xref\n0 {len(objs) + 1}\n".encode() + b"0000000000 65535 f \n"
    for off in offsets:
        out += f"{off:010d} 00000 n \n".encode()
    out += (f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\n"
            f"startxref\n{xref_at}\n%%EOF\n").encode()
    with open(path, "wb") as f:
        f.write(bytes(out))

make_pdf(os.path.join(tmp, "sample.pdf"), "SMOKE-PDF hello pdf")

# --- 3. convert through the engine's own router -----------------------------
from notch_engine.registry import ext_kind, REGISTRY  # noqa: E402
import notch_engine.converters.text  # noqa: E402,F401  (registers text/office)
import notch_engine.converters.media  # noqa: E402,F401 (registers pdf/image/url)

fails, untested = [], []

def convert(name, expect):
    path = os.path.join(tmp, name)
    kind = ext_kind(path)
    fn = REGISTRY.get(kind)
    if fn is None:
        print(f"{name}: FAIL (no converter registered for kind {kind!r})")
        fails.append(name)
        return
    try:
        out = fn(path, {}, lambda *a: None)
    except Exception as e:  # noqa: BLE001
        msg = str(e)
        if "poppler missing" in msg:
            print(f"{name}: 未测 — {msg}")
            untested.append(name)
        else:
            print(f"{name}: FAIL — {type(e).__name__}: {msg}")
            fails.append(name)
        return
    if expect in out:
        print(f"{name}: OK ({len(out)} chars, marker {expect!r} found)")
    else:
        print(f"{name}: FAIL — output lacks {expect!r}: {out[:120]!r}")
        fails.append(name)

for name, marker in [("sample.txt", "SMOKE-TXT"), ("sample.html", "SMOKE-HTML"),
                     ("sample.docx", "SMOKE-DOCX"), ("sample.xlsx", "SMOKE-XLSX"),
                     ("sample.pptx", "SMOKE-PPTX"), ("sample.pdf", "SMOKE-PDF")]:
    convert(name, marker)

print(f"summary: fails={fails} untested={untested}")
sys.exit(1 if fails else 0)
PY

SIGN_RC=0
codesign --verify --deep --strict "$APP" 2>&1 || SIGN_RC=$?
if [ "$SIGN_RC" -eq 0 ]; then
  echo "codesign --verify --deep --strict: OK (bundle intact after the run)"
else
  echo "codesign --verify --deep --strict: FAILED (rc=$SIGN_RC)"
fi

if [ "$CONV_RC" -eq 0 ] && [ "$SIGN_RC" -eq 0 ]; then
  echo "SMOKE OK"
  exit 0
fi
echo "SMOKE FAILED (conversions=$CONV_RC codesign=$SIGN_RC)"
exit 1