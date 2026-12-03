"""Publish the phone app (static files of app/web only - no data, no keys) to GitHub Pages,
then write PHONE_QR.html: the QR holds the Pages link + the relay link + the read-only view key.

    python publish.py            # copy web -> site, commit, push, enable Pages, make the QR
    python publish.py --qr       # only remake the QR page

Repo: https://github.com/<owner>/smc-desk  (public: GitHub Pages needs it; it contains only the UI)
"""
import base64
import io
import json
import shutil
import subprocess
import sys
from pathlib import Path

import qrcode

HERE = Path(__file__).parent
WEB = HERE.parent / "web"
SITE = HERE / "site"
REPO = "smc-desk"


def sh(*cmd, cwd=SITE, check=True):
    return subprocess.run(cmd, cwd=cwd, check=check, capture_output=True, text=True).stdout.strip()


def owner():
    return sh("gh", "api", "user", "--jq", ".login", cwd=HERE)


def publish():
    user = owner()
    if not (SITE / ".git").exists():
        SITE.mkdir(exist_ok=True)
        exists = subprocess.run(["gh", "repo", "view", f"{user}/{REPO}"], capture_output=True).returncode == 0
        if not exists:
            sh("gh", "repo", "create", REPO, "--public", "--description", "SMC Desk phone app (UI only)", cwd=HERE)
        sh("git", "init", "-q", "-b", "main")
        sh("git", "remote", "add", "origin", f"https://github.com/{user}/{REPO}.git")
    for p in SITE.iterdir():                       # mirror web/ exactly (keep .git)
        if p.name == ".git":
            continue
        shutil.rmtree(p) if p.is_dir() else p.unlink()
    shutil.copytree(WEB, SITE, dirs_exist_ok=True)
    (SITE / ".nojekyll").write_text("")
    sh("git", "add", "-A")
    if sh("git", "status", "--porcelain"):
        sh("git", "commit", "-q", "-m", "SMC Desk phone app update")
        sh("git", "push", "-q", "-u", "origin", "main")
        print("pushed")
    else:
        print("no changes")
    # enable Pages from main / (ignored if already on)
    subprocess.run(["gh", "api", "-X", "POST", f"repos/{user}/{REPO}/pages",
                    "-f", "source[branch]=main", "-f", "source[path]=/"], capture_output=True)
    return f"https://{user}.github.io/{REPO}/"


def make_qr(site_url):
    cfg = json.loads((HERE / "phone_config.json").read_text(encoding="utf-8"))
    frag = base64.urlsafe_b64encode(json.dumps({"u": cfg["url"], "k": cfg["view"]}, separators=(",", ":")).encode()).decode()
    link = site_url + "#key=" + frag
    q = qrcode.QRCode(border=3, box_size=7, error_correction=qrcode.constants.ERROR_CORRECT_L)
    q.add_data(link)
    q.make(fit=True)
    b = io.BytesIO()
    q.make_image().save(b, "PNG")
    html = f"""<!doctype html><meta charset="utf-8"><title>SMC Desk - phone QR</title>
<body style="margin:0;min-height:100vh;display:grid;place-items:center;background:#0a0c11;color:#eef0f6;font:17px/1.6 'Segoe UI',sans-serif;text-align:center">
<div><h1 style="margin:0 0 6px;background:linear-gradient(90deg,#22c55e,#818cf8);-webkit-background-clip:text;color:transparent">Scan to install SMC Desk</h1>
<img alt="QR code" width="480" style="border-radius:20px;margin:12px 0" src="data:image/png;base64,{base64.b64encode(b.getvalue()).decode()}">
<p>Open the link in <b>Chrome</b> &rarr; menu &#8942; &rarr; <b>Add to Home screen</b> &rarr; <b>Install</b><br>
<span style="color:#f59e0b">This QR is like a password (read-only key): do not share or post it.</span></p></div></body>"""
    out = HERE / "PHONE_QR.html"
    out.write_text(html, encoding="utf-8")
    (HERE / "site_url.txt").write_text(site_url)
    print("QR:", out)


if __name__ == "__main__":
    if "--qr" in sys.argv:
        make_qr((HERE / "site_url.txt").read_text().strip())
    else:
        make_qr(publish())
