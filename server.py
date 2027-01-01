#!/usr/bin/env python3
"""Small local UI server. It only writes a selection file; it never runs host commands."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import time
from pathlib import Path
from urllib.parse import urlsplit, parse_qs

DATA_DIR = Path(os.environ.get("DATA_DIR", "/data"))
SELECTION_FILE = DATA_DIR / "selections.json"
LOG_FILE = DATA_DIR / "install.log"
STATUS_FILE = DATA_DIR / "install.status"
PROGRESS_FILE = DATA_DIR / "install.progress"
ACTIVE_FILE = DATA_DIR / "install.active"
BATCH_FILE = DATA_DIR / "install.batch"
CURRENT_BATCH_FILE = DATA_DIR / "install.current-batch"
ALLOWED_IDS = {
    "upgrade.refresh",
    "upgrade.apply",
    "essentials.git",
    "essentials.curl",
    "essentials.wget",
    "essentials.build-essential",
    "codecs.mint-meta",
    "flatpak.package",
    "flatpak.flathub",
    "tray.package",
    "tray.enable",
    "zsh.package",
    "zsh.oh-my-zsh",
    "zsh.default-shell",
    "ssh-client.package",
    "ssh-server.package",
    "ssh-server.enable",
    "media.vlc",
    "media.mpv",
    "copyq.package",
    "docker.engine",
    "docker.compose",
    "gnome.xorg",
    "media.ffmpeg",
    "python.venv",
}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        request = urlsplit(self.path)
        if self.path == "/api/status":
            selected = []
            saved = SELECTION_FILE.exists()
            if saved:
                try:
                    selected = json.loads(SELECTION_FILE.read_text()).get("selected", [])
                except (OSError, json.JSONDecodeError):
                    selected = []
                    saved = False
            self.reply(200, json.dumps({"selected": selected, "saved": saved}).encode(), "application/json")
            return
        if request.path == "/api/progress":
            try:
                offset = int(parse_qs(request.query).get("offset", ["0"])[0])
                if offset < 0:
                    raise ValueError
            except ValueError:
                self.reply(400, b"Invalid offset", "text/plain; charset=utf-8")
                return
            try:
                status = STATUS_FILE.read_text(encoding="utf-8").strip()
            except OSError:
                status = "waiting"
            try:
                raw_progress = PROGRESS_FILE.read_text(encoding="utf-8").strip()
                percent_text, label = raw_progress.split("|", 1)
                percent = max(0, min(100, int(percent_text)))
            except (OSError, ValueError):
                percent, label = 0, "Aguardando confirmação"
            try:
                with LOG_FILE.open("rb") as log_file:
                    total = log_file.seek(0, os.SEEK_END)
                    if offset > total:
                        offset = 0
                    log_file.seek(offset)
                    chunk = log_file.read(65536).decode("utf-8", errors="replace")
                    next_offset = log_file.tell()
            except OSError:
                total, next_offset, chunk = 0, 0, ""
            try:
                active = json.loads(ACTIVE_FILE.read_text(encoding="utf-8"))
                if not isinstance(active, list):
                    active = []
            except (OSError, json.JSONDecodeError):
                active = []
            try:
                batch_id = CURRENT_BATCH_FILE.read_text(encoding="utf-8").strip()
            except OSError:
                batch_id = ""
            body = json.dumps({
                "status": status,
                "percent": percent,
                "label": label,
                "chunk": chunk,
                "offset": next_offset,
                "total": total,
                "active": active,
                "batch_id": batch_id,
            }).encode()
            self.reply(200, body, "application/json")
            return
        if self.path not in ("/", "/index.html"):
            self.reply(404, b"Not found", "text/plain; charset=utf-8")
            return
        try:
            body = Path("index.html").read_bytes()
        except OSError:
            self.reply(500, b"UI indisponivel", "text/plain; charset=utf-8")
            return
        self.reply(200, body, "text/html; charset=utf-8")

    def do_POST(self):
        if self.path != "/api/selections":
            self.reply(404, b"Not found", "text/plain; charset=utf-8")
            return
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if size < 1 or size > 4096:
                raise ValueError("invalid body size")
            payload = json.loads(self.rfile.read(size))
            selected = payload.get("selected")
            if not isinstance(selected, list) or any(item not in ALLOWED_IDS for item in selected):
                raise ValueError("invalid selection")
        except (ValueError, json.JSONDecodeError, TypeError):
            self.reply(400, b"Selecao invalida", "text/plain; charset=utf-8")
            return
        DATA_DIR.mkdir(parents=True, exist_ok=True)
        try:
            active = json.loads(ACTIVE_FILE.read_text(encoding="utf-8"))
            if active:
                self.reply(409, b'{"error":"batch_running"}', "application/json")
                return
        except (OSError, json.JSONDecodeError):
            pass
        try:
            status = STATUS_FILE.read_text(encoding="utf-8").strip()
        except OSError:
            status = "waiting"
        if status in {"queued", "running"}:
            self.reply(409, b'{"error":"batch_running"}', "application/json")
            return
        request_id = str(time.time_ns())
        temp = SELECTION_FILE.with_suffix(".tmp")
        temp.write_text(json.dumps({"selected": sorted(set(selected))}) + "\n")
        temp.replace(SELECTION_FILE)
        STATUS_FILE.write_text("queued\n", encoding="utf-8")
        PROGRESS_FILE.write_text("0|Aguardando o executor iniciar o lote\n", encoding="utf-8")
        batch_temp = BATCH_FILE.with_suffix(".tmp")
        batch_temp.write_text(json.dumps({"request_id": request_id}) + "\n")
        batch_temp.replace(BATCH_FILE)
        self.reply(200, json.dumps({"saved": True, "request_id": request_id}).encode(), "application/json")

    def log_message(self, fmt, *args):
        # Keep requests local and quiet; do not log UI activity.
        return

    def reply(self, status, body, content_type):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
