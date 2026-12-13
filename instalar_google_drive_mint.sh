#!/usr/bin/env bash
# Mint Drive 2.1.0 — instalador independente para Linux Mint.
# Execute SEM sudo. Fontes legíveis incorporados; nenhuma credencial embutida.
set -Eeuo pipefail
umask 077
RCLONE_RELEASE='v1.76.1'
MINT_DRIVE_STAGE=''
cleanup() {
    if [[ -n ${MINT_DRIVE_STAGE:-} && -d $MINT_DRIVE_STAGE ]]; then
        rm -rf -- "$MINT_DRIVE_STAGE"
    fi
}
trap cleanup EXIT
trap 'printf "\nO instalador parou na linha %s. Confira a mensagem acima. Não apague os caches das contas.\n" "$LINENO" >&2' ERR

if [[ ${1:-} == '--help' || ${1:-} == '-h' ]]; then
    printf '%s\n' 'Uso: bash instalar_google_drive_mint.sh' '     bash instalar_google_drive_mint.sh --extract PASTA_NOVA' 'Execute no Terminal do Mint, como seu usuário normal. A opção --extract apenas salva os fontes.'
    exit 0
fi
if [[ ${1:-} == '--extract' ]]; then
    [[ $# -eq 2 && -n $2 ]] || { printf '%s\n' 'Informe uma pasta nova de destino.' >&2; exit 2; }
    [[ ! -e $2 && ! -L $2 ]] || { printf '%s\n' 'A pasta de extração já existe; escolha outra.' >&2; exit 2; }
elif [[ $# -ne 0 ]]; then
    printf '%s\n' 'Opção desconhecida. Use --help.' >&2
    exit 2
else
    [[ $EUID -ne 0 ]] || { printf '%s\n' 'Execute como usuário normal, sem sudo antes do script.' >&2; exit 1; }
    [[ -t 0 ]] || { printf '%s\n' 'Abra um Terminal interativo para instalar.' >&2; exit 1; }
    command -v apt-get >/dev/null || { printf '%s\n' 'Este instalador requer Linux Mint/Ubuntu com APT.' >&2; exit 1; }
    if ! command -v systemctl >/dev/null || ! systemctl --user show-environment >/dev/null; then
        printf '%s\n' 'Não há sessão systemd deste usuário. Entre normalmente no Mint e abra o Terminal.' >&2; exit 1
    fi
    command -v flock >/dev/null || { printf '%s\n' 'Instale o pacote util-linux antes de continuar.' >&2; exit 1; }
    mkdir -p -- "$HOME/.config"
    exec {MINT_DRIVE_INSTALL_LOCK}>"$HOME/.config/mint-drive-install.lock"
    flock -n "$MINT_DRIVE_INSTALL_LOCK" || { printf '%s\n' 'Outro instalador Mint Drive está em execução.' >&2; exit 1; }
fi
MINT_DRIVE_STAGE=$(mktemp -d -t mint-drive-install.XXXXXXXX)

cat > "$MINT_DRIVE_STAGE/mint_drive.py" <<'MINT_DRIVE_CORE_SOURCE'
#!/usr/bin/python3
"""Mint Drive 2: user services and conservative Google Drive streaming.

No import-time side effects.  Configuration, cache and services are per account.
The local API uses authenticated Unix sockets; no TCP listener is created.
"""
from __future__ import annotations

import argparse
import base64
import configparser
import contextlib
import datetime as dt
import fcntl
import getpass
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import uuid

VERSION = "2.1.0"
APP_ID = "io.github.MintDrive.Client"
HOME = Path.home()
APP = HOME / ".local/share/mint-drive"
BASE = HOME / ".config/mint-drive"
DATA = HOME / ".local/share/mint-drive-data"
UNITS = HOME / ".config/systemd/user"
SLUG_RE = re.compile(r"[a-z][a-z0-9_-]{0,31}\Z")
PROBES: dict = {}
PROBE_LOCK = threading.Lock()
WRITE_BACK = 5
OAUTH_HELP = "https://rclone.org/drive/#making-your-own-client-id"


class DriveError(RuntimeError):
    """An actionable error safe to present to the user."""


def valid_slug(value):
    if not isinstance(value, str) or not SLUG_RE.fullmatch(value):
        raise DriveError("Nome da conta inválido. Use letras minúsculas, números, _ ou -, começando por letra (até 32 caracteres).")
    return value


def private_dir(path):
    path = Path(path)
    if path.is_symlink():
        raise DriveError(f"Diretório privado não pode ser link simbólico: {path}")
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.stat().st_uid != os.getuid() or not path.is_dir():
        raise DriveError(f"Diretório pertence a outro usuário: {path}")
    path.chmod(0o700)
    return path


def atomic_write(path, text, mode=0o600):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        raise DriveError(f"Arquivo de configuração não pode ser link: {path}")
    fd, tmp = tempfile.mkstemp(prefix="." + path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            data = text.encode("utf-8") if isinstance(text, str) else text
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
            os.fchmod(stream.fileno(), mode)
        os.replace(tmp, path)
        dfd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def save_settings(slug, value):
    private_dir(BASE / valid_slug(slug))
    atomic_write(BASE / slug / "settings.json", json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def load_settings(slug):
    slug = valid_slug(slug)
    path = BASE / slug / "settings.json"
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise DriveError(f"Configuração ausente ou inválida para {slug}: {exc}") from exc
    if not isinstance(value, dict):
        raise DriveError(f"Configuração inválida para {slug}: era esperado um objeto JSON.")
    for key in ("mount", "cache", "rclone"):
        if not isinstance(value.get(key), str) or not Path(value[key]).is_absolute():
            raise DriveError(f"Caminho inválido na configuração: {slug}/{key}.")
    try:
        value["size"] = int(value["size"])
        value["min_free"] = int(value.get("min_free", 50))
        if not 1 <= value["min_free"] <= 99999:
            raise ValueError("reserva inválida")
    except (KeyError, TypeError, ValueError) as exc:
        raise DriveError(f"Configuração de cache inválida no perfil {slug}.") from exc
    if not 1 <= value["size"] <= 99999:
        raise DriveError("Limite de cache inválido.")
    value.setdefault("label", slug)
    if not isinstance(value["label"], str) or not value["label"].strip():
        raise DriveError(f"Nome de exibição inválido no perfil {slug}.")
    value.setdefault("min_free", 50)
    value.setdefault("schema", 1)
    value["slug"] = slug
    if not isinstance(value.get("password"), str) or not value["password"]:
        raise DriveError("Credencial do controle local ausente. Execute novamente o instalador.")
    return value


def list_accounts():
    if not BASE.exists():
        return []
    accounts = []
    for path in sorted(BASE.glob("*/settings.json")):
        slug = path.parent.name
        if SLUG_RE.fullmatch(slug):
            try:
                accounts.append(load_settings(slug))
            except DriveError as exc:
                accounts.append(dict(slug=slug, label=slug, mount="", cache="", size=0, config_error=str(exc)))
    return accounts


@contextlib.contextmanager
def lock_file(path):
    private_dir(Path(path).parent)
    with open(path, "a", encoding="utf-8") as stream:
        os.chmod(path, 0o600)
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise DriveError("Outra operação desta conta ou instalação ainda está em andamento.") from exc
        yield stream


def runtime_dir():
    root = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"))
    if not root.is_absolute() or not root.is_dir() or root.is_symlink():
        raise DriveError("Sessão de usuário indisponível. Entre na sessão gráfica do Mint.")
    info = root.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise DriveError("Diretório da sessão não é privado para este usuário.")
    return private_dir(root / "mint-drive")


def socket_path(slug):
    path = runtime_dir() / (valid_slug(slug) + ".sock")
    if len(os.fsencode(path)) >= 104:
        raise DriveError("Caminho de sessão longo demais para socket Unix.")
    return path


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=5):
        super().__init__("localhost", timeout=timeout)
        self.path = str(path)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def rc(slug, method, data=None, timeout=5):
    c = load_settings(slug)
    path = socket_path(slug)
    if path.exists():
        conn = UnixHTTPConnection(path, timeout)
    elif c.get("port") and 1024 <= int(c["port"]) < 65536:
        # Read/control compatibility with a still-running version 1 account.
        # HTTPConnection bypasses environment proxy settings.
        conn = http.client.HTTPConnection("127.0.0.1", int(c["port"]), timeout=timeout)
    else:
        raise DriveError("O serviço da conta não está respondendo.")
    auth = base64.b64encode(("mintdrive:" + c["password"]).encode()).decode()
    try:
        conn.request("POST", "/" + method, body=json.dumps(data or {}).encode(),
                     headers={"Authorization": "Basic " + auth, "Content-Type": "application/json"})
        response = conn.getresponse()
        raw = response.read(4 * 1024 * 1024)
        value = json.loads(raw)
        if response.status != 200 or (method != "job/status" and value.get("error")):
            raise DriveError(f"Controle local: {method} não concluiu (HTTP {response.status}).")
        return value
    except (OSError, ValueError, http.client.HTTPException) as exc:
        raise DriveError("Não foi possível consultar o serviço desta conta.") from exc
    finally:
        conn.close()


def _unescape_mount(value):
    return re.sub(r"\\([0-7]{3})", lambda match: chr(int(match.group(1), 8)), value)


def mount_info(path, text=None):
    """Read kernel metadata without stat() on a possibly unresponsive FUSE mount."""
    text = Path("/proc/self/mountinfo").read_text() if text is None else text
    target = str(Path(path))
    for line in reversed(text.splitlines()):
        left, sep, right = line.partition(" - ")
        a, b = left.split(), right.split()
        if sep and len(a) >= 5 and len(b) >= 2 and _unescape_mount(a[4]) == target:
            return {"fstype": b[0], "source": _unescape_mount(b[1]), "path": target}
    return None


def managed_mount(c):
    info = mount_info(c["mount"])
    if not info:
        return False
    return info["fstype"] in ("fuse.rclone", "fuse.rclone3") and info["source"] in ("mint-drive-" + c["slug"], "drive:")


def run(command, timeout=30, capture=True, check=True, **kwargs):
    try:
        result = subprocess.run(command, timeout=timeout, text=True,
                                capture_output=capture, **kwargs)
    except subprocess.TimeoutExpired as exc:
        raise DriveError("A operação demorou mais que o previsto. Consulte o diagnóstico.") from exc
    if check and result.returncode:
        detail = (result.stderr or result.stdout or "").strip()[-1500:] if capture else ""
        raise DriveError(f"A operação não concluiu (código {result.returncode}). {redact(detail)}")
    return result


def rclone_env(extra=None):
    # A shell's RCLONE_CONFIG_* / DRIVE_* variables must not switch the
    # account or cache underneath this profile's recorded identity.
    env = {key: value for key, value in os.environ.items() if not key.startswith("RCLONE_")}
    env.update(extra or {})
    return env


def systemctl(action, slug, timeout=130):
    return run(["systemctl", "--user", action, "mint-drive@" + valid_slug(slug) + ".service"], timeout=timeout)


def _rclone_processes(c):
    """Same-user rclone instances owning this mount or cache, without signals."""
    found = []
    for path in Path("/proc").iterdir():
        if not path.name.isdigit():
            continue
        try:
            if path.stat().st_uid != os.getuid():
                continue
            args = [x.decode(errors="replace") for x in (path / "cmdline").read_bytes().split(b"\0") if x]
            if args and Path(args[0]).name == "rclone" and "mount" in args:
                if c["mount"] in args or c["cache"] in args:
                    found.append(int(path.name))
        except (OSError, ValueError):
            pass
    return found


def prepare_mount(c):
    path = Path(c["mount"])
    if _rclone_processes(c):
        raise DriveError("Já existe um processo Rclone usando este ponto ou cache. Não será iniciado outro.")
    info = mount_info(path)
    if info:
        if not managed_mount(c):
            raise DriveError("O caminho já contém outra montagem; ela foi preservada.")
        # Only an orphan owned by this profile may be recovered.
        result = run(["fusermount3", "-u", "--", str(path)], timeout=10, check=False)
        if result.returncode and info["source"] == "mint-drive-" + c["slug"]:
            run(["fusermount3", "-uz", "--", str(path)], timeout=10)
        elif result.returncode:
            raise DriveError("Montagem antiga ocupada. Feche os programas que a utilizam ou encerre a sessão.")
        if mount_info(path):
            raise DriveError("Não foi possível recuperar o ponto de montagem.")
    if path.is_symlink():
        raise DriveError("O ponto de montagem não pode ser link simbólico.")
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.stat().st_uid != os.getuid():
        raise DriveError("Ponto de montagem pertence a outro usuário.")
    if any(path.iterdir()):
        raise DriveError(f"Há arquivos locais em {path}. Mova-os para outra pasta antes de iniciar. Nada foi apagado ou ocultado.")
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fchmod(fd, 0o700)
        return fd
    except OSError:
        os.close(fd)
        raise


def mount_arguments(c):
    return [c["rclone"], "--config", str(BASE / c["slug"] / "rclone.conf"), "mount", "drive:", c["mount"],
            "--cache-dir", c["cache"], "--vfs-cache-mode", "full", "--vfs-cache-max-size", str(c["size"]) + "G",
            "--vfs-cache-max-age", "720h", "--vfs-cache-min-free-space", str(c["min_free"]) + "G",
            "--vfs-cache-poll-interval", "30s", "--vfs-write-back", str(WRITE_BACK) + "s",
            "--dir-cache-time", "5m", "--poll-interval", "30s", "--attr-timeout", "1s",
            "--buffer-size", "8M", "--vfs-read-ahead", "32M", "--transfers", "4", "--drive-chunk-size", "16M",
            "--drive-use-trash=true", "--drive-export-formats", "link.html", "--umask", "077",
            "--devname", "mint-drive-" + c["slug"], "--log-level", "NOTICE", "--stats", "0",
            "--rc", "--rc-addr", "unix://" + str(socket_path(c["slug"]))]


def notify_systemd(message):
    address = os.environ.get("NOTIFY_SOCKET")
    if address:
        if address.startswith("@"):
            address = "\0" + address[1:]
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.connect(address)
            sock.sendall(message.encode())


def mount_account(slug):
    c = load_settings(slug)
    private_dir(c["cache"])
    # A lock is held for the whole mount lifetime, not just setup.
    with lock_file(Path(c["cache"]) / ".mint-drive.lock"):
        fd = prepare_mount(c)
        child = None
        stopping = False
        def stop_handler(signum, _frame):
            nonlocal stopping
            stopping = True
            if child and child.poll() is None:
                child.send_signal(signal.SIGTERM)
        signal.signal(signal.SIGTERM, stop_handler)
        signal.signal(signal.SIGINT, stop_handler)
        try:
            path = socket_path(slug)
            if path.exists():
                if not stat.S_ISSOCK(path.lstat().st_mode):
                    raise DriveError("O caminho do controle local está ocupado por outro arquivo.")
                path.unlink()
            env = rclone_env({"RCLONE_RC_USER": "mintdrive", "RCLONE_RC_PASS": c["password"]})
            env.pop("NOTIFY_SOCKET", None)
            child = subprocess.Popen(mount_arguments(c), env=env, cwd=HOME)
            deadline = time.monotonic() + 100
            ready = False
            while child.poll() is None and not stopping:
                if managed_mount(c):
                    # fd predates the FUSE mount: chmod affects only the hidden
                    # underlying directory, NEVER a directory on Google Drive.
                    os.fchmod(fd, 0o500)
                    notify_systemd("READY=1\nSTATUS=Google Drive montado")
                    ready = True
                    break
                if time.monotonic() >= deadline:
                    child.terminate()
                    break
                time.sleep(0.2)
            code = child.wait()
            return code if code >= 0 else 1
        finally:
            if child and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
            os.fchmod(fd, 0o500)
            os.close(fd)


def cleanup_mount(slug):
    c = load_settings(slug)
    if _rclone_processes(c):
        return
    info = mount_info(c["mount"])
    if info and managed_mount(c):
        result = run(["fusermount3", "-u", "--", c["mount"]], check=False, timeout=10)
        if result.returncode and info["source"] == "mint-drive-" + slug:
            run(["fusermount3", "-uz", "--", c["mount"]], check=False, timeout=10)
    if not mount_info(c["mount"]):
        path = Path(c["mount"])
        if path.is_dir() and not path.is_symlink() and not any(path.iterdir()):
            path.chmod(0o500)


def _clean_queue(slug):
    disk = rc(slug, "vfs/stats").get("diskCache")
    if not isinstance(disk, dict) or any(key not in disk for key in ("uploadsQueued", "uploadsInProgress", "erroredFiles")):
        raise DriveError("Não foi possível verificar a fila de envio. A conta continuará montada.")
    if any(disk[key] for key in ("uploadsQueued", "uploadsInProgress", "erroredFiles")) or disk.get("outOfSpace"):
        raise DriveError("Há envios pendentes ou erros no cache. Feche os arquivos e aguarde; a conta continuará montada.")
    return disk


def safe_stop(slug):
    c = load_settings(slug)
    with lock_file(BASE / slug / ".operation.lock"):
        if not mount_info(c["mount"]):
            systemctl("stop", slug)
            return "Serviço parado. O cache e a conta foram preservados."
        if not managed_mount(c):
            raise DriveError("Outro sistema está montado neste caminho. Nada foi alterado.")
        _clean_queue(slug)
        busy = run(["fuser", "-m", "-M", "--", c["mount"]], timeout=10, check=False)
        if busy.returncode == 0 or busy.stdout.strip():
            raise DriveError("Há arquivos ou uma pasta abertos nesta conta. Feche editores e terminais que usam a pasta e tente novamente.")
        if busy.returncode not in (0, 1):
            raise DriveError("Não foi possível verificar os programas usando a pasta.")
        time.sleep(WRITE_BACK + 1)
        _clean_queue(slug)
        if not managed_mount(c):
            raise DriveError("A montagem mudou durante a verificação. Confira o estado da unidade.")
        # Kernel must accept a normal unmount: never lazy or force here.
        result = run(["fusermount3", "-u", "--", c["mount"]], timeout=15, check=False)
        if result.returncode:
            raise DriveError("A pasta ainda está ocupada. Feche os programas que a usam; a montagem foi mantida.")
        systemctl("stop", slug)
        return "Conta desmontada após verificar a fila. Arquivos locais de cache preservados."


def stop_all_accounts():
    failures = []
    for account in list_accounts():
        try:
            safe_stop(account["slug"])
        except (DriveError, OSError) as exc:
            failures.append(f"{account['label']}: {exc}")
    return failures


def start_account(slug):
    with lock_file(BASE / valid_slug(slug) / ".operation.lock"):
        return _start_account(slug)


def _start_account(slug):
    systemctl("start", slug)
    if not managed_mount(load_settings(slug)):
        raise DriveError("O serviço iniciou, mas a montagem ainda não está pronta. Consulte o diagnóstico.")
    with PROBE_LOCK:
        if not PROBES.get(slug, {}).get("busy"):
            PROBES.pop(slug, None)
    return "Conta montada. A conexão com Google será verificada pelo painel."


def prepare_accounts():
    failures = []
    accounts = list_accounts()
    for account in accounts:
        slug = account["slug"]
        label = account.get("label", slug)
        if account.get("config_error"):
            failures.append(f"{label}: {account['config_error']}")
            continue
        try:
            if not managed_mount(account):
                start_account(slug)
        except (DriveError, OSError) as exc:
            failures.append(f"{label}: não foi possível montar. {exc}")
            continue
        _auto_probe(slug)
    if failures:
        return "Algumas contas precisam de atenção:\n" + "\n".join(failures)
    if not accounts:
        return "Nenhuma conta configurada. Use Adicionar conta Google para começar."
    return "Montagens prontas. Acompanhe a verificação na coluna Conexão."


def open_account(slug):
    c = load_settings(slug)
    if not managed_mount(c):
        raise DriveError("A conta não está montada. Clique em Iniciar antes de abrir a pasta.")
    subprocess.Popen(["xdg-open", c["mount"]], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def open_web(slug):
    c = load_settings(slug)
    email = c.get("identity", {}).get("emailAddress")
    url = "https://drive.google.com/drive/u/0/my-drive"
    if email:
        url = "https://drive.google.com/drive/?" + urllib.parse.urlencode({"authuser": email})
    subprocess.Popen(["xdg-open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def refresh_account(slug):
    job = rc(slug, "vfs/refresh", {"_async": True})
    return f"Atualização da pasta raiz solicitada (tarefa {job.get('jobid', 'local')}). Subpastas são atualizadas ao navegar ou pelo monitoramento do Drive."


def _probe(slug):
    jobid = None
    try:
        jobid = rc(slug, "operations/about", {"fs": "drive:", "_async": True})["jobid"]
        deadline = time.monotonic() + 18
        while time.monotonic() < deadline:
            job = rc(slug, "job/status", {"jobid": jobid})
            if job.get("finished"):
                if job.get("error") or not job.get("success", False):
                    raise DriveError("Google Drive não confirmou a conexão. Verifique a internet e a autorização da conta.")
                result = dict(online=True, checked=time.monotonic(), busy=False, message="Conexão com Google verificada")
                with PROBE_LOCK:
                    PROBES[slug] = result
                return result["message"]
            time.sleep(0.4)
        raise DriveError("Google Drive não respondeu à verificação no prazo previsto.")
    except Exception as exc:
        with PROBE_LOCK:
            PROBES[slug] = dict(online=False, checked=time.monotonic(), busy=False, message="Conexão não confirmada")
        if isinstance(exc, DriveError):
            raise
        raise DriveError("Conexão não confirmada. Verifique internet, autorização e diagnóstico.") from exc
    finally:
        if jobid is not None:
            try:
                rc(slug, "job/stop", {"jobid": jobid}, timeout=2)
            except DriveError:
                pass


def probe_account(slug):
    with PROBE_LOCK:
        if PROBES.get(slug, {}).get("busy"):
            return "A verificação da conexão já está em andamento."
        PROBES.setdefault(slug, {})["busy"] = True
    return _probe(slug)


def _auto_probe(slug):
    with PROBE_LOCK:
        p = PROBES.setdefault(slug, {})
        if p.get("busy") or time.monotonic() - p.get("checked", -1000) < 60:
            return dict(p)
        p["busy"] = True
    def worker():
        try:
            _probe(slug)
        except DriveError:
            pass
    threading.Thread(target=worker, daemon=True).start()
    with PROBE_LOCK:
        return dict(PROBES.get(slug, {}))


def account_status(slug):
    value = dict(slug=slug, label=slug, mounted=False, state="stopped", message="Conta parada", detail="",
                 cache_bytes=0, cache_limit=0, queued=0, uploading=0, in_use=0, errors=0, online=None)
    try:
        c = load_settings(slug)
        value.update(label=c["label"], cache_limit=c["size"] * 1024**3)
        if not managed_mount(c):
            value["detail"] = "Inicie a conta para acessar os arquivos."
            return value
        value["mounted"] = True
        v = rc(slug, "vfs/stats")
        disk = v.get("diskCache", {})
        if not all(key in disk for key in ("uploadsQueued", "uploadsInProgress", "bytesUsed", "erroredFiles")):
            raise DriveError("Estatísticas de cache indisponíveis.")
        counts = dict(queued=int(disk["uploadsQueued"]), uploading=int(disk["uploadsInProgress"]),
                      cache_bytes=int(disk["bytesUsed"]), errors=int(disk["erroredFiles"]), in_use=int(v.get("inUse", 0)))
        value.update(counts)
        retrying = False
        if counts["queued"]:
            queue = rc(slug, "vfs/queue").get("queue") or []
            retrying = any(int(item.get("tries", 0)) > 0 for item in queue)
        p = _auto_probe(slug)
        value["online"] = p.get("online")
        value["detail"] = f"Fila: {counts['queued']} | Enviando: {counts['uploading']} | Erros de cache: {counts['errors']}"
        if disk.get("outOfSpace") or counts["errors"]:
            value.update(state="error", message="Atenção: erro de envio ou espaço insuficiente")
        elif retrying:
            value.update(state="warning", message="Envio falhou · nova tentativa pendente")
        elif p.get("online") is False:
            value.update(state="offline", message="Montado · conexão não confirmada")
        elif counts["queued"] or counts["uploading"]:
            value.update(state="busy", message="Enviando alterações" if counts["uploading"] else "Alterações aguardando envio")
        elif p.get("online") is True:
            value.update(state="ready", message="Conectado · sem envios pendentes conhecidos")
        else:
            value.update(state="checking", message="Montado · verificando conexão")
        return value
    except Exception as exc:
        value.update(state="error", message="Conta requer atenção", detail=str(exc))
        return value


def activity_text(slug):
    current = rc(slug, "core/stats").get("transferring") or []
    done = rc(slug, "core/transferred").get("transferred") or []
    queue = rc(slug, "vfs/queue").get("queue") or []
    lines = ["TRANSFERÊNCIAS EM ANDAMENTO"]
    lines.extend(f"{x.get('percentage', '?')}%  {x.get('name', '')}" for x in current)
    if not current:
        lines.append("Nenhuma transferência em andamento informada pelo serviço.")
    lines.extend(["", "FILA DE ENVIO"])
    lines.extend(f"{x.get('name', '')} | tentativas: {x.get('tries', 0)}" for x in queue)
    if not queue:
        lines.append("Sem itens na fila. Arquivos ainda abertos podem não aparecer aqui.")
    lines.extend(["", "HISTÓRICO DESDE O INÍCIO DESTE SERVIÇO"])
    for x in reversed(done[-40:]):
        lines.append(f"{x.get('what', 'transferência')} | {x.get('name', '')} | {x.get('error') or 'concluído'}")
    if not done:
        lines.append("Nenhuma transferência registrada.")
    return "\n".join(lines)


def redact(text):
    lines = []
    for line in str(text).splitlines():
        if re.search(r"(?i)(access_token|refresh_token|client_secret|authorization|password|RCLONE_RC_PASS)[\"'\s:=]+", line):
            lines.append("[linha com credencial omitida]")
        else:
            lines.append(line)
    return "\n".join(lines)


def diagnostics_text(slug):
    c = load_settings(slug)
    lines = [f"Mint Drive {VERSION} | perfil: {slug}", f"Pasta: {c['mount']}", f"Cache: {c['cache']}",
             "Credenciais e conteúdo de arquivos não são incluídos neste relatório.", ""]
    for command in (["systemctl", "--user", "status", "--no-pager", "mint-drive@" + slug + ".service"],
                    ["journalctl", "--user", "-u", "mint-drive@" + slug + ".service", "-n", "60", "--no-pager"]):
        result = run(command, check=False, timeout=15)
        lines.append(result.stdout or result.stderr)
    return redact("\n".join(lines))


def launch_terminal(args):
    if not args or args[0] not in ("add", "reconnect", "manage"):
        raise DriveError("Ação de configuração inválida.")
    command = ["/usr/bin/python3", str(APP / "mint_drive.py"), *args]
    for name in ("gnome-terminal", "mate-terminal", "xfce4-terminal", "xterm", "x-terminal-emulator"):
        exe = shutil.which(name)
        if exe:
            option = {"gnome-terminal": "--", "mate-terminal": "-x", "xfce4-terminal": "--execute"}.get(name, "-e")
            prefix = [exe, option]
            subprocess.Popen(prefix + command, cwd=HOME)
            return
    raise DriveError("Abra o Terminal e execute: " + shlex.join(command))


def _inside(path, parent):
    try:
        path.relative_to(parent)
        return True
    except ValueError:
        return False


def offline_copy(slug, relative, destination):
    c = load_settings(slug)
    relative = str(relative).strip()
    parts = relative.split("/")
    if not relative or relative.startswith("/") or ".." in parts or "\x00" in relative or not Path(relative).parts:
        raise DriveError("Selecione uma pasta ou arquivo específico dentro do Drive, sem caminho absoluto nem '..'.")
    dest = Path(destination).expanduser().absolute()
    # Resolve local destination, but do not traverse a remote mount to validate it.
    accounts = list_accounts()
    for account in accounts:
        for key in ("mount", "cache"):
            if account.get(key) and _inside(dest, Path(account[key])):
                raise DriveError("Escolha um destino local fora dos Drives e dos caches.")
    dest = dest.resolve()
    for parent in (APP, BASE, DATA, HOME / "GoogleDrive"):
        if _inside(dest, parent.resolve()):
            raise DriveError("Escolha uma pasta independente fora dos diretórios do aplicativo.")
    for account in accounts:
        for key in ("mount", "cache"):
            if not account.get(key):
                continue
            path = Path(account[key])
            protected = path.parent.resolve() / path.name if key == "mount" else path.resolve()
            if _inside(dest, protected):
                raise DriveError("O destino aponta para uma montagem ou cache do Drive.")
    # Copy to a new child, so existing local work can never be overwritten.
    dest.mkdir(parents=True, exist_ok=True)
    if not dest.is_dir():
        raise DriveError("O destino da cópia precisa ser uma pasta local.")
    stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
    output = dest / ("Drive_" + slug + "_" + stamp + "_" + uuid.uuid4().hex[:6])
    output.mkdir(mode=0o700)
    log = output / "copia.log"
    with log.open("w", encoding="utf-8") as stream:
        command = [c["rclone"], "--config", str(BASE / slug / "rclone.conf"), "copy", "drive:" + relative, str(output / "arquivos"),
                   "--drive-export-formats", "docx,xlsx,pptx,svg,pdf", "--create-empty-src-dirs", "--log-level", "NOTICE", "--stats", "30s"]
        result = subprocess.run(command, stdout=stream, stderr=stream, text=True, env=rclone_env())
    if result.returncode:
        raise DriveError(f"Cópia não concluída. Os arquivos já baixados e o registro foram preservados em {output}.")
    atomic_write(output / "LEIA-ME.txt", "Cópia independente baixada do Google Drive.\nAlterações nesta pasta não são enviadas automaticamente.\nDocumentos Google foram exportados; alguns recursos podem não existir no formato exportado.\n")
    return f"Cópia concluída em {output}. Alterações locais nesta cópia não retornam automaticamente ao Drive."


def read_remote(path):
    parser = configparser.ConfigParser(interpolation=None)
    try:
        parser.read(path, encoding="utf-8")
        d = dict(parser["drive"])
        token = json.loads(d["token"])
        if d.get("type") != "drive" or d.get("scope", "drive") != "drive" or not token.get("refresh_token") or not token.get("access_token"):
            raise ValueError("tipo, escopo ou token")
        if not d.get("client_id") or not d.get("client_secret"):
            raise ValueError("OAuth próprio ausente")
        if any(d.get(key, "").strip() for key in ("service_account_file", "service_account_credentials", "impersonate")):
            raise ValueError("este cliente usa login OAuth pessoal, sem substituição por conta de serviço")
        return d
    except (KeyError, ValueError, configparser.Error) as exc:
        raise DriveError("Autorização incompleta. Use OAuth próprio, remote drive, acesso completo e arquivo sem senha interativa.") from exc


def verify_remote(config, executable):
    read_remote(config)
    result = run([str(executable), "--config", str(config), "about", "drive:", "--json", "--retries", "1",
                  "--low-level-retries", "1", "--contimeout", "8s", "--timeout", "15s"], timeout=35, check=False, env=rclone_env())
    if result.returncode:
        raise DriveError("Não foi possível acessar o Google Drive. Confira a autorização, a API Drive habilitada e a conexão; a configuração anterior foi preservada.")
    d = read_remote(config)  # rclone may have refreshed the access token.
    access = json.loads(d["token"])["access_token"]
    request = urllib.request.Request("https://www.googleapis.com/drive/v3/about?fields=user(permissionId,emailAddress,displayName,me)",
                                     headers={"Authorization": "Bearer " + access})
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            identity = json.load(response)["user"]
        if identity.get("me") is not True or not identity.get("permissionId"):
            raise ValueError("identidade ausente")
        return identity
    except Exception as exc:
        raise DriveError("A conta respondeu, mas sua identidade não pôde ser validada. Nenhuma configuração ativa foi substituída.") from exc


def same_identity(old, new):
    return bool(old.get("permissionId")) and old.get("permissionId") == new.get("permissionId")


def same_root(old, new):
    return all(old.get(key, "") == new.get(key, "") for key in ("root_folder_id", "team_drive", "shared_with_me"))


def _ask(prompt, default=None):
    value = input(prompt + (f" [{default}]" if default is not None else "") + ": ").strip()
    return value or default or ""


def _oauth_settings():
    available = []
    for c in list_accounts():
        try:
            d = read_remote(BASE / c["slug"] / "rclone.conf")
            available.append((c["slug"], d))
        except DriveError:
            pass
    if available:
        print("Você pode reutilizar o aplicativo OAuth de uma conta já configurada; o login Google será independente.")
        for index, (slug, _) in enumerate(available, 1):
            print(f"  {index}. Aplicativo OAuth de {slug}")
        choice = _ask("Número para reutilizar ou 0 para criar/informar outro", "1")
        if choice.isdigit() and 1 <= int(choice) <= len(available):
            d = available[int(choice) - 1][1]
            return d["client_id"], d["client_secret"]
    print("\nCrie um OAuth Client ID do tipo Desktop app, habilite a Google Drive API e configure o consentimento.")
    print("Aplicativo externo em Testing pode expirar a autorização em sete dias. Contas institucionais seguem as regras do administrador.")
    print("Instruções oficiais: " + OAUTH_HELP)
    client_id = _ask("Client ID").strip()
    if not client_id.endswith(".apps.googleusercontent.com") or any(x.isspace() for x in client_id):
        raise DriveError("Client ID não parece ser um ID OAuth do Google.")
    secret = getpass.getpass("Client Secret (entrada oculta): ").strip()
    if not secret:
        raise DriveError("Client Secret vazio.")
    return client_id, secret


def _authorize(config, executable):
    print("\nO Rclone abrirá o navegador. Escolha cuidadosamente a conta Google para este perfil.")
    print("Se perguntar sobre navegador local, responda Sim. Para Meu Drive, responda Não a Shared Drive.")
    result = run([str(executable), "--config", str(config), "config", "reconnect", "drive:"],
                 timeout=None, capture=False, check=False, env=rclone_env())
    if result.returncode:
        raise DriveError("Autorização cancelada ou não concluída; nenhuma conta ativa foi alterada.")


def add_account():
    with lock_file(BASE / ".setup.lock"):
        slug = valid_slug(_ask("Nome curto da nova conta (pessoal, usp, pesquisa)", "pessoal" if not list_accounts() else "conta2"))
        folder = BASE / slug
        if (folder / "settings.json").exists():
            raise DriveError("Esse perfil já existe. Use Reconectar ou escolha outro nome para a nova conta.")
        private_dir(folder)
        label = _ask("Nome exibido no painel", slug)
        if len(label) > 100 or any(ord(ch) < 32 for ch in label):
            raise DriveError("Nome exibido inválido.")
        amount = _ask("Limite desejado de cache em GiB (não será reservado antecipadamente)", "200")
        if not amount.isdigit() or not 1 <= int(amount) <= 99999:
            raise DriveError("Informe um número inteiro entre 1 e 99999.")
        executable = APP / "bin/rclone"
        client_id, secret = _oauth_settings()
        fd, temporary = tempfile.mkstemp(prefix=".authorize-", suffix=".conf", dir=folder)
        os.close(fd)
        staged = Path(temporary)
        try:
            parser = configparser.ConfigParser(interpolation=None)
            parser["drive"] = dict(type="drive", scope="drive", client_id=client_id, client_secret=secret)
            with staged.open("w", encoding="utf-8") as stream:
                parser.write(stream)
            staged.chmod(0o600)
            _authorize(staged, executable)
            identity = verify_remote(staged, executable)
            print("Conta autorizada: " + identity.get("emailAddress", identity.get("displayName", slug)))
            root = read_remote(staged)
            for c in list_accounts():
                if same_identity(c.get("identity", {}), identity):
                    other = read_remote(BASE / c["slug"] / "rclone.conf")
                    if same_root(other, root):
                        raise DriveError(f"Essa conta e raiz já estão no perfil {c['slug']}. Use esse perfil; uma segunda montagem simultânea aumenta conflitos.")
            mount_parent = HOME / "GoogleDrive"
            mount_parent.mkdir(parents=True, exist_ok=True)
            mount = mount_parent.resolve() / slug
            cache = DATA / slug / "cache"
            private_dir(cache)
            if mount_info(mount) or mount.is_symlink():
                raise DriveError("O caminho proposto já é um link ou montagem.")
            mount.mkdir(parents=True, exist_ok=True, mode=0o700)
            if any(mount.iterdir()):
                raise DriveError("O ponto de montagem contém arquivos locais. Eles foram preservados.")
            mount.chmod(0o500)
            disk = shutil.disk_usage(cache)
            reserve = min(50, max(2, int(disk.total / 1024**3 * 0.02)))
            c = dict(schema=2, slug=slug, label=label, mount=str(mount), cache=str(cache), size=int(amount),
                     min_free=reserve, password=secrets.token_urlsafe(32), rclone=str(executable), identity=identity)
            atomic_write(folder / "rclone.conf", staged.read_bytes())
            save_settings(slug, c)
            add_bookmark(c)
        finally:
            staged.unlink(missing_ok=True)
        systemctl("enable", slug)
        print(start_account(slug))
        print("Pasta: " + c["mount"])
        print("Cada conta adicional terá sua própria configuração, cache e serviço.")


def reconnect_account(slug):
    folder = BASE / valid_slug(slug)
    with lock_file(BASE / ".setup.lock"), lock_file(folder / ".operation.lock"):
        c = load_settings(slug)
        old_config = folder / "rclone.conf"
        identity = c.get("identity")
        if not identity:
            # Version 1 has no identity record. Validate the old token first.
            try:
                identity = verify_remote(old_config, c["rclone"])
                c["identity"] = identity
                save_settings(slug, c)
            except DriveError as exc:
                raise DriveError("Este perfil antigo não possui identidade registrada e a autorização antiga não pode ser validada. Preserve seu cache. Adicione um perfil com outro nome; a recuperação de envios antigos precisa ser verificada antes de reusar esse cache.") from exc
        fd, temporary = tempfile.mkstemp(prefix=".reconnect-", suffix=".conf", dir=folder)
        os.close(fd)
        staged = Path(temporary)
        try:
            atomic_write(staged, old_config.read_bytes())
            before = read_remote(staged)
            _authorize(staged, c["rclone"])
            new_identity = verify_remote(staged, c["rclone"])
            if not same_identity(identity, new_identity) or not same_root(before, read_remote(staged)):
                raise DriveError("O login ou a raiz selecionados são diferentes dos originais. A conta e seu cache foram preservados. Use Adicionar conta para o novo login.")
            was_mounted = managed_mount(c)
            if was_mounted:
                # A failed token can prevent draining the queue. Credentials for
                # the SAME verified account can safely replace the old token,
                # with cache preserved; explain and require closed applications.
                print("Feche arquivos e pastas desta conta antes de continuar. O cache será preservado.")
                _ask("Pressione Enter quando tiver fechado os programas")
                result = run(["fusermount3", "-u", "--", c["mount"]], timeout=15, check=False)
                if result.returncode:
                    raise DriveError("A pasta ainda está ocupada. Nada foi substituído; feche os programas e reconecte novamente.")
            systemctl("stop", slug)
            atomic_write(folder / "rclone.conf.before-reconnect", old_config.read_bytes())
            atomic_write(old_config, staged.read_bytes())
            c["identity"] = new_identity
            save_settings(slug, c)
            print(_start_account(slug))
        finally:
            staged.unlink(missing_ok=True)


def add_bookmark(c):
    uri = Path(c["mount"]).as_uri()
    for folder in (HOME / ".config/gtk-3.0", HOME / ".config/gtk-4.0"):
        path = folder / "bookmarks"
        lines = path.read_text(encoding="utf-8").splitlines() if path.exists() else []
        if not any(line.split(" ", 1)[0] == uri for line in lines):
            lines.append(uri + " Google Drive - " + c["label"])
            atomic_write(path, "\n".join(lines) + "\n")


def desktop_directory():
    path = Path(run(["xdg-user-dir", "DESKTOP"], timeout=5).stdout.strip())
    if not path.is_absolute() or not path.is_dir() or path == HOME:
        raise DriveError("A área de trabalho não está disponível.")
    return path


def google_drive_icon(transferring=False):
    filename = "google-drive-sync.svg" if transferring else "google-drive.svg"
    icon = APP / filename
    return str(icon) if icon.is_file() else ("emblem-synchronizing" if transferring else "folder-remote")


def install_transfer_icon():
    icon = APP / "google-drive.svg"
    if not icon.is_file():
        return
    base, closing, _ = icon.read_text(encoding="utf-8").rpartition("</svg>")
    if not closing:
        return
    badge = (
        '<circle cx="632" cy="573" r="157" fill="#1558b0" stroke="#fff" stroke-width="29"/>'
        '<path fill="none" stroke="#fff" stroke-width="33" stroke-linecap="round" '
        'stroke-linejoin="round" d="M557 569a77 77 0 0 1 127-58l21 21m0-49v49h-49'
        'M707 578a77 77 0 0 1-127 58l-21-21m0 49v-49h49"/>'
    )
    atomic_write(APP / "google-drive-sync.svg", base + badge + "</svg>\n", 0o644)


def autostart_enabled():
    path = HOME / ".config/autostart/mint-drive.desktop"
    if not path.is_file():
        return False
    entry = path.read_text(encoding="utf-8").casefold().splitlines()
    return "hidden=true" not in entry and "x-gnome-autostart-enabled=false" not in entry


def write_autostart(entry, enabled):
    path = HOME / ".config/autostart/mint-drive.desktop"
    lines = [line for line in entry.splitlines()
             if line.partition("=")[0].casefold() not in ("hidden", "x-gnome-autostart-enabled")]
    lines.append("Hidden=false" if enabled else "Hidden=true")
    lines.append("X-GNOME-Autostart-enabled=" + str(enabled).lower())
    atomic_write(path, "\n".join(lines) + "\n")


def desktop_shortcuts_visible():
    desktop = desktop_directory()
    return any(is_drive_shortcut(path) for path in desktop.glob("Google Drive - *.desktop"))


def is_drive_shortcut(path):
    if path.is_symlink() or not path.is_file():
        return False
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    return f"Icon={APP / 'google-drive.svg'}" in lines and any(line.startswith("Exec=nemo ") for line in lines)


def set_preferences(autostart, show_desktop):
    with lock_file(BASE / ".setup.lock"):
        desktop = desktop_directory()
        for pattern in ("Google Drive - *.desktop", ".Google Drive - *.desktop"):
            for path in desktop.glob(pattern):
                if not is_drive_shortcut(path):
                    continue
                name = path.name.lstrip(".")
                dest = desktop / (name if show_desktop else "." + name)
                if dest != path:
                    if dest.exists() or dest.is_symlink():
                        raise DriveError(f"Já existe um atalho com esse nome: {dest.name}")
                    path.rename(dest)
        if show_desktop:
            for c in list_accounts():
                if c.get("config_error"):
                    continue
                path = desktop / f"Google Drive - {c['slug']}.desktop"
                command = "Exec=nemo " + desktop_quote(c["mount"])
                legacy_command = 'Exec=nemo "' + c["mount"] + '"'
                if any(is_drive_shortcut(p) and
                       any(line in (command, legacy_command) for line in p.read_text(encoding="utf-8").splitlines())
                       for p in desktop.glob("Google Drive - *.desktop")):
                    continue
                if path.exists() or path.is_symlink():
                    raise DriveError(f"Já existe um atalho com esse nome: {path.name}")
                name = c["label"].replace("\\", "\\\\")
                entry = (f"[Desktop Entry]\nType=Application\nName=Google Drive - {name}\n"
                         f"{command}\nIcon={google_drive_icon()}\nTerminal=false\n")
                atomic_write(path, entry, 0o755)
                run(["gio", "set", str(path), "metadata::trusted", "true"], check=False, timeout=5)
        entry = desktop_entry()
        entry = "\n".join(line + " --background" if line.startswith("Exec=") else line
                          for line in entry.splitlines())
        write_autostart(entry, autostart)
    return "Configurações salvas."


def rename_account(slug, label):
    label = label.strip()
    if not label or len(label) > 100 or any(ord(ch) < 32 for ch in label):
        raise DriveError("Informe um nome entre 1 e 100 caracteres, em uma única linha.")
    with lock_file(BASE / ".setup.lock"):
        c = load_settings(slug)
        c["label"] = label
        save_settings(slug, c)
        try:
            desktop = run(["xdg-user-dir", "DESKTOP"], timeout=5).stdout.strip()
            if desktop and Path(desktop).is_absolute():
                expected = 'Exec=nemo "' + c["mount"] + '"'
                for shortcut in Path(desktop).glob("*Google Drive - *.desktop"):
                    if shortcut.is_symlink() or not shortcut.is_file():
                        continue
                    lines = shortcut.read_text(encoding="utf-8").splitlines()
                    if not any(line in (expected, "Exec=nemo " + desktop_quote(c["mount"])) for line in lines) or f"Icon={APP / 'google-drive.svg'}" not in lines:
                        continue
                    name = "Name=Google Drive - " + label.replace("\\", "\\\\")
                    updated = [name if line.startswith("Name=") else line for line in lines]
                    atomic_write(shortcut, "\n".join(updated) + "\n", shortcut.stat().st_mode & 0o777)
        except (DriveError, OSError, UnicodeError):
            return "Nome salvo no Mint Drive. Não foi possível atualizar o atalho da área de trabalho."
    return "Nome da unidade atualizado."


def desktop_quote(value):
    # Desktop Entry has string escaping AND Exec quoting. Escape both layers.
    value = str(value).replace("%", "%%")
    quoted = value.replace("\\", "\\\\").replace('"', '\\"').replace("`", "\\`").replace("$", "\\$")
    return '"' + quoted.replace("\\", "\\\\") + '"'


def desktop_entry():
    command = "/usr/bin/python3 " + desktop_quote(APP / "mint_drive_gui.py")
    return (
        "[Desktop Entry]\nType=Application\nName=Mint Drive\n"
        "Comment=Gerenciar contas Google Drive\n"
        f"Exec={command}\nIcon={google_drive_icon()}\nStartupWMClass={APP_ID}\n"
        "Terminal=false\nCategories=Network;\nStartupNotify=true\n"
    )


def register_desktop_launcher():
    directory = HOME / ".local/share/applications"
    entry = desktop_entry()
    atomic_write(directory / (APP_ID + ".desktop"), entry)
    legacy = directory / "mint-drive.desktop"
    if legacy.is_file() and not legacy.is_symlink():
        old_entry = legacy.read_text(encoding="utf-8")
        command = "Exec=/usr/bin/python3 " + desktop_quote(APP / "mint_drive_gui.py")
        if command in old_entry.splitlines() and "NoDisplay=true" not in old_entry.splitlines():
            atomic_write(legacy, old_entry.rstrip("\n") + "\nNoDisplay=true\n")


def service_text():
    return """[Unit]
Description=Mint Drive (%i) - Google Drive via Rclone
StartLimitIntervalSec=0

[Service]
Type=notify
NotifyAccess=main
ExecStart=/usr/bin/python3 \"%h/.local/share/mint-drive/mint_drive.py\" mount %i
ExecStopPost=/usr/bin/python3 \"%h/.local/share/mint-drive/mint_drive.py\" cleanup %i
Restart=on-failure
RestartSec=20s
TimeoutStartSec=120s
TimeoutStopSec=120s
KillMode=mixed
UMask=0077
Environment=PATH=/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
"""


def install_program(source):
    source = Path(source).resolve()
    for filename in ("mint_drive.py", "mint_drive_gui.py", "rclone", "LEIA-ME_Mint_Drive.md"):
        if not (source / filename).is_file():
            raise DriveError("Instalação incompleta: falta " + filename)
    with lock_file(BASE / ".setup.lock"):
        private_dir(APP)
        private_dir(APP / "bin")
        previous = APP / "previous"
        private_dir(previous)
        for filename in ("mint_drive.py", "mint_drive_gui.py", "LEIA-ME_Mint_Drive.md"):
            target = APP / filename
            if target.exists():
                atomic_write(previous / filename, target.read_bytes())
            atomic_write(target, (source / filename).read_bytes(), 0o700 if filename.endswith(".py") else 0o600)
        target = APP / "bin/rclone"
        if target.exists():
            atomic_write(previous / "rclone", target.read_bytes(), 0o700)
        atomic_write(target, (source / "rclone").read_bytes(), 0o700)
        unit_path = UNITS / "mint-drive@.service"
        if unit_path.exists():
            atomic_write(previous / "mint-drive@.service", unit_path.read_bytes())
        atomic_write(unit_path, service_text())
        icon_source = source / "google-drive.svg"
        if icon_source.is_file():
            atomic_write(APP / "google-drive.svg", icon_source.read_bytes(), 0o644)
        install_transfer_icon()
        register_desktop_launcher()
        autostart_path = HOME / ".config/autostart/mint-drive.desktop"
        enabled = not autostart_path.exists() or autostart_enabled()
        entry = desktop_entry()
        entry = "\n".join(line + " --background" if line.startswith("Exec=") else line
                          for line in entry.splitlines())
        write_autostart(entry, enabled)
        # Retire only launchers known to have been generated by version 1.
        for directory in (HOME / ".config/autostart", HOME / ".local/share/applications"):
            for path in directory.glob("mint-drive-*.desktop"):
                text = path.read_text(encoding="utf-8", errors="replace")
                if str(APP / "drive.py") in text and " tray " in text:
                    atomic_write(previous / (directory.name + "-" + path.name), path.read_bytes())
                    path.unlink()
        accounts = list_accounts()
        for c in accounts:
            if c.get("config_error"):
                print("ATENÇÃO: " + c["config_error"])
                continue
            # Preserve config, remote name and exact cache path to recover pending writes.
            c.update(schema=2, rclone=str(APP / "bin/rclone"))
            save_settings(c["slug"], c)
            add_bookmark(c)
        run(["systemctl", "--user", "daemon-reload"])
        for c in accounts:
            if c.get("config_error"):
                continue
            if managed_mount(c):
                print(f"Conta {c['slug']}: montagem atual preservada; o novo serviço será usado no próximo início da conta.")
            else:
                print(f"Conta {c['slug']} preservada. Use Iniciar no painel.")
    print(f"\nMint Drive {VERSION} instalado. Configurações e caches anteriores foram preservados.")


def manage():
    while True:
        print("\nMint Drive " + VERSION)
        accounts = list_accounts()
        print("Contas: " + (", ".join(c["slug"] for c in accounts) or "nenhuma"))
        print("1 Adicionar conta   2 Abrir painel   3 Reconectar conta   4 Iniciar conta   0 Sair")
        answer = _ask("Escolha", "1" if not accounts else "2")
        try:
            if answer == "1":
                add_account()
            elif answer == "2":
                subprocess.Popen(["/usr/bin/python3", str(APP / "mint_drive_gui.py")], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                return
            elif answer == "3":
                reconnect_account(valid_slug(_ask("Nome curto da conta")))
            elif answer == "4":
                print(start_account(valid_slug(_ask("Nome curto da conta"))))
            elif answer == "0":
                return
        except DriveError as exc:
            print("\n" + str(exc), file=sys.stderr)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Mint Drive — contas Google no Linux Mint")
    parser.add_argument("action", choices=["install", "manage", "add", "reconnect", "mount", "cleanup", "status", "start", "stop", "diagnostics"])
    parser.add_argument("argument", nargs="?")
    args = parser.parse_args(argv)
    os.umask(0o077)
    try:
        if args.action in ("add", "reconnect", "manage") and not sys.stdin.isatty():
            raise DriveError("Execute esta configuração em um terminal interativo.")
        if args.action == "install":
            install_program(args.argument)
        elif args.action == "manage":
            manage()
        elif args.action == "add":
            add_account()
        else:
            slug = valid_slug(args.argument)
            if args.action == "mount":
                return mount_account(slug)
            if args.action == "cleanup":
                cleanup_mount(slug)
            elif args.action == "reconnect":
                reconnect_account(slug)
            elif args.action == "status":
                print(json.dumps(account_status(slug), ensure_ascii=False, indent=2))
            elif args.action == "start":
                print(start_account(slug))
            elif args.action == "stop":
                print(safe_stop(slug))
            elif args.action == "diagnostics":
                print(diagnostics_text(slug))
        return 0
    except (DriveError, OSError, ValueError, KeyboardInterrupt, EOFError) as exc:
        print("\nMint Drive: " + (str(exc) or "Operação interrompida."), file=sys.stderr)
        if args.action in ("add", "reconnect") and sys.stdin.isatty():
            try:
                input("Pressione Enter para fechar este terminal.")
            except (KeyboardInterrupt, EOFError):
                pass
        return 1


if __name__ == "__main__":
    sys.exit(main())
MINT_DRIVE_CORE_SOURCE

cat > "$MINT_DRIVE_STAGE/mint_drive_gui.py" <<'MINT_DRIVE_GUI_SOURCE'
#!/usr/bin/python3
"""GTK 3 interface for Mint Drive.

The storage and credential operations live in mint_drive.py. Every potentially
blocking core call is made from a worker thread; only GTK updates run on GTK's
main thread. The application never interprets an empty queue as cloud-wide
synchronization. The tray exit action safely stops account services.
"""
from __future__ import annotations

import datetime
import os
import pathlib
import sys
import threading
import traceback
import webbrowser

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf, Gio, GLib, Gtk

import mint_drive as core


def human_bytes(value):
    """Use binary units, matching the cache settings displayed by the core."""
    try:
        number = max(0, float(value))
    except (ValueError, TypeError):
        return "—"
    for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
        if number < 1024 or unit == "PiB":
            return (f"{number:.1f} {unit}" if unit != "B" else f"{int(number)} B")
        number /= 1024


class MintDriveApplication(Gtk.Application):
    def __init__(self):
        super().__init__(application_id=core.APP_ID,
                         flags=Gio.ApplicationFlags.HANDLES_COMMAND_LINE)
        self.window = None
        self.indicator = None
        self.indicator_api = None
        self.legacy_icon = None
        self.indicator_working = False
        self.background_requested = False
        self.poll_busy = False
        self.shutting_down = False
        self.accounts = {}
        self.statuses = {}
        self.running_actions = {}
        self.account_menu_labels = {}
        self.account_menu_actions = {}
        self.menu_signature = None
        self.buttons = []
        self._initial_command = True
        self._poll_timer = None
        self.refresh_pending = False

    def do_startup(self):
        Gtk.Application.do_startup(self)
        # Keep the primary application alive when its window is hidden.
        self.hold()
        self._build_window()
        self._build_indicator()
        self._poll_timer = GLib.timeout_add_seconds(5, self._periodic_poll)
        GLib.timeout_add_seconds(2, self._check_indicator)

    def do_command_line(self, command_line):
        args = command_line.get_arguments()[1:]
        if any(arg not in ("--background", "--help", "-h") for arg in args):
            self._command_output(command_line, "Uso: mint_drive_gui.py [--background]\n", error=True)
            return 2
        if "--help" in args or "-h" in args:
            self._command_output(command_line, "Mint Drive: painel gráfico de contas. Opção: --background.\n")
            if self._initial_command:
                self.quit()
            return 0
        first = self._initial_command
        self._initial_command = False
        if first:
            if "--background" in args:
                self.poll()
            self._action("__startup__", "Preparando montagens e verificando a conexão",
                         lambda _: core.prepare_accounts())
        if "--background" in args and first:
            self.background_requested = True
            if self.indicator is None and self.legacy_icon is None:
                self.activate()
        else:
            self.activate()
        return 0

    @staticmethod
    def _command_output(command_line, text, error=False):
        method = getattr(command_line, "printerr_literal" if error else "print_literal", None)
        if method is not None:
            method(text)
        else:
            print(text, end="", file=sys.stderr if error else sys.stdout)

    def do_activate(self):
        if self.window is not None:
            self.window.show_all()
            self.window.present()
            self._update_details()
            self.poll()

    def do_shutdown(self):
        self.shutting_down = True
        if self._poll_timer:
            GLib.source_remove(self._poll_timer)
        if self.legacy_icon:
            self.legacy_icon.set_visible(False)
        if self.indicator is not None:
            try:
                self.indicator.set_status(self.indicator_api.IndicatorStatus.PASSIVE)
            except Exception:
                pass
        Gtk.Application.do_shutdown(self)

    def _build_window(self):
        self.window = Gtk.ApplicationWindow(application=self)
        self.window.set_title("Mint Drive — Contas Google")
        self.window.set_wmclass(core.APP_ID, core.APP_ID)
        icon = core.google_drive_icon()
        if os.path.isabs(icon):
            self.window.set_icon_list([GdkPixbuf.Pixbuf.new_from_file_at_scale(icon, size, size, True)
                                       for size in (24, 32, 48, 64)])
        self.window.set_default_size(1060, 640)
        self.window.set_position(Gtk.WindowPosition.CENTER)
        self.window.connect("delete-event", self._window_delete)

        header = Gtk.HeaderBar()
        header.set_title("Mint Drive")
        header.set_subtitle("Arquivos na nuvem, acesso pelo computador")
        header.set_show_close_button(True)
        add = Gtk.Button.new_with_label("Adicionar conta Google")
        add.connect("clicked", lambda *_: self._add_account())
        header.pack_start(add)
        refresh = Gtk.Button.new_from_icon_name("view-refresh-symbolic", Gtk.IconSize.BUTTON)
        refresh.set_tooltip_text("Atualizar o painel de contas")
        refresh.connect("clicked", lambda *_: self.poll())
        header.pack_end(refresh)
        settings = Gtk.Button.new_with_label("Configurações")
        settings.connect("clicked", lambda *_: self._settings_dialog())
        header.pack_end(settings)
        self.window.set_titlebar(header)

        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        outer.set_border_width(16)
        self.window.add(outer)
        introduction = Gtk.Label(
            label="Selecione uma conta para abrir os arquivos ou verificar as transferências. "
                  "Cada conta mantém sua própria pasta e seu próprio cache.")
        introduction.set_line_wrap(True)
        introduction.set_xalign(0)
        outer.pack_start(introduction, False, False, 0)

        # Hidden slug is the stable key; updating rows preserves selection/focus.
        self.model = Gtk.ListStore(str, str, str, str, str, str)
        self.tree = Gtk.TreeView(model=self.model)
        self.tree.set_headers_visible(True)
        self.tree.set_enable_search(True)
        self.tree.set_search_column(1)
        for title, index, width in (("Conta", 1, 150), ("Estado", 2, 260),
                                    ("Cache local", 3, 170), ("Envios", 4, 150),
                                    ("Conexão", 5, 130)):
            renderer = Gtk.CellRendererText()
            column = Gtk.TreeViewColumn(title, renderer, text=index)
            column.set_resizable(True)
            column.set_min_width(width)
            column.set_expand(index == 2)
            self.tree.append_column(column)
        self.tree.get_selection().connect("changed", lambda *_: self._update_details())
        self.tree.connect("row-activated", lambda *_: self._selected_action("Abrindo pasta", core.open_account))
        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scroll.set_shadow_type(Gtk.ShadowType.IN)
        scroll.add(self.tree)
        outer.pack_start(scroll, True, True, 0)

        self.detail_label = Gtk.Label(label="Consultando contas…")
        self.detail_label.set_selectable(True)
        self.detail_label.set_line_wrap(True)
        self.detail_label.set_xalign(0)
        outer.pack_start(self.detail_label, False, False, 0)
        self.path_label = Gtk.Label(label="")
        self.path_label.set_selectable(True)
        self.path_label.set_line_wrap(True)
        self.path_label.set_xalign(0)
        outer.pack_start(self.path_label, False, False, 0)

        grid = Gtk.Grid(column_spacing=8, row_spacing=8)
        actions = [
            ("Abrir pasta", lambda *_: self._selected_action("Abrindo pasta", core.open_account)),
            ("Abrir Drive na web", lambda *_: self._open_web()),
            ("Atividade recente", lambda *_: self._selected_action("Consultando atividade", core.activity_text, text_title="Atividade recente")),
            ("Verificar conexão", lambda *_: self._selected_action("Verificando conexão", core.probe_account, show_success=True)),
            ("Atualizar pasta raiz", lambda *_: self._selected_action("Atualizando pasta raiz", core.refresh_account, show_success=True)),
            ("Baixar cópia local…", lambda *_: self._offline_dialog()),
            ("Iniciar montagem", lambda *_: self._selected_action("Iniciando montagem", core.start_account, show_success=True)),
            ("Desmontar com segurança", lambda *_: self._selected_action("Desmontando", core.safe_stop, show_success=True)),
            ("Reconectar conta", lambda *_: self._reconnect()),
            ("Editar nome da unidade…", lambda *_: self._rename_dialog()),
        ]
        diagnostic_button = Gtk.Button.new_with_label("Diagnóstico")
        diagnostic_button.connect("clicked", lambda *_: self._selected_action(
            "Consultando diagnóstico", core.diagnostics_text, text_title="Diagnóstico"))
        header.pack_end(diagnostic_button)
        self.buttons.append(diagnostic_button)
        for index, (label, callback) in enumerate(actions):
            button = Gtk.Button.new_with_label(label)
            button.set_hexpand(True)
            button.connect("clicked", callback)
            grid.attach(button, index % 5, index // 5, 1, 1)
            self.buttons.append(button)
        outer.pack_start(grid, False, False, 0)

        footer = Gtk.Label(
            label="O cache não fixa arquivos permanentemente para uso offline. "
                  "Feche os arquivos antes de desmontar e confira a fila de envios. "
                  "Fechar este painel não interrompe as montagens.")
        footer.set_line_wrap(True)
        footer.set_xalign(0)
        footer.get_style_context().add_class("dim-label")
        outer.pack_start(footer, False, False, 0)
        self.operation_label = Gtk.Label(label=f"Mint Drive {core.VERSION}")
        self.operation_label.set_xalign(0)
        self.operation_label.set_line_wrap(True)
        outer.pack_start(self.operation_label, False, False, 0)
        self._update_details()

    def _window_delete(self, *_):
        if self.indicator_working:
            self.window.hide()
            return True
        # No usable tray: preserve discoverability and use the normal application
        # exit path, which refuses to abandon downloads started by this panel.
        self._quit_requested()
        return True

    def _build_indicator(self):
        self.tray_menu = Gtk.Menu()
        for namespace in ("AyatanaAppIndicator3", "AppIndicator3"):
            try:
                gi.require_version(namespace, "0.1")
                module = getattr(__import__("gi.repository", fromlist=[namespace]), namespace)
                self.indicator_api = module
                self.indicator = module.Indicator.new(
                    "mint-drive", core.google_drive_icon(), module.IndicatorCategory.APPLICATION_STATUS)
                self.indicator.set_status(module.IndicatorStatus.ACTIVE)
                self.indicator.set_title("Mint Drive")
                self.indicator.set_menu(self.tray_menu)
                break
            except (ValueError, ImportError, AttributeError):
                self.indicator = None
                self.indicator_api = None
        if self.indicator is None:
            try:
                self.legacy_icon = Gtk.StatusIcon.new_from_icon_name("folder-remote")
                self.legacy_icon.set_title("Mint Drive")
                self.legacy_icon.set_tooltip_text("Mint Drive — Gerenciar contas Google")
                self.legacy_icon.set_visible(True)
                self.legacy_icon.connect("activate", lambda icon: self._popup_legacy(icon, 0, Gtk.get_current_event_time()))
                self.legacy_icon.connect("popup-menu", self._popup_legacy)
            except Exception:
                self.legacy_icon = None
        self._rebuild_tray()

    def _popup_legacy(self, icon, button, timestamp):
        self.tray_menu.popup(None, None, Gtk.StatusIcon.position_menu, icon, button, timestamp)

    def _check_indicator(self):
        if self.shutting_down:
            return False
        if self.legacy_icon is not None:
            self.indicator_working = bool(self.legacy_icon.is_embedded())
            if not self.indicator_working and self.background_requested:
                self.activate()
            return False
        if self.indicator is None:
            return False

        def check_host():
            present = False
            try:
                bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
                result = bus.call_sync(
                    "org.freedesktop.DBus", "/org/freedesktop/DBus",
                    "org.freedesktop.DBus", "NameHasOwner",
                    GLib.Variant("(s)", ("org.kde.StatusNotifierWatcher",)),
                    GLib.VariantType("(b)"), Gio.DBusCallFlags.NONE, 2000, None)
                present = bool(result.unpack()[0])
            except Exception:
                present = False
            GLib.idle_add(self._indicator_checked, present)
        threading.Thread(target=check_host, daemon=True).start()
        return False

    def _indicator_checked(self, present):
        if self.shutting_down:
            return False
        self.indicator_working = present
        if not present and self.background_requested:
            self.activate()
        return False

    def _tray_item(self, menu, label, callback=None):
        item = Gtk.MenuItem(label=label)
        if callback:
            item.connect("activate", callback)
        else:
            item.set_sensitive(False)
        menu.append(item)
        return item

    def _rebuild_tray(self):
        signature = tuple((slug, info.get("label", slug)) for slug, info in sorted(self.accounts.items()))
        if signature == self.menu_signature:
            return
        self.menu_signature = signature
        for child in self.tray_menu.get_children():
            self.tray_menu.remove(child)
            child.destroy()
        self.account_menu_labels.clear()
        self.account_menu_actions.clear()
        self._tray_item(self.tray_menu, "Abrir painel de contas", lambda *_: self.activate())
        self._tray_item(self.tray_menu, "Adicionar conta Google", lambda *_: self._add_account())
        self.tray_menu.append(Gtk.SeparatorMenuItem())
        if not self.accounts:
            self._tray_item(self.tray_menu, "Nenhuma conta configurada")
        for slug, info in sorted(self.accounts.items()):
            parent = Gtk.MenuItem(label=info.get("label", slug))
            submenu = Gtk.Menu()
            parent.set_submenu(submenu)
            self.tray_menu.append(parent)
            state_item = self._tray_item(submenu, "Consultando estado…")
            self.account_menu_labels[slug] = (parent, state_item)
            account_actions = []
            for label, callback in (
                ("Abrir pasta", lambda _, s=slug: self._action(s, "Abrindo pasta", core.open_account)),
                ("Atividade recente", lambda _, s=slug: self._action(s, "Consultando atividade", core.activity_text, text_title="Atividade recente")),
                ("Verificar conexão", lambda _, s=slug: self._action(s, "Verificando conexão", core.probe_account, show_success=True)),
                ("Iniciar montagem", lambda _, s=slug: self._action(s, "Iniciando montagem", core.start_account, show_success=True)),
                ("Desmontar com segurança", lambda _, s=slug: self._action(s, "Desmontando", core.safe_stop, show_success=True)),
            ):
                account_actions.append(self._tray_item(submenu, label, callback))
            self.account_menu_actions[slug] = account_actions
        self.tray_menu.append(Gtk.SeparatorMenuItem())
        self._tray_item(self.tray_menu, "Sair do indicador e desmontar unidades",
                        lambda *_: self._quit_requested(unmount=True))
        self.tray_menu.show_all()

    def _quit_requested(self, unmount=False):
        if "__shutdown__" in self.running_actions:
            return
        if self.running_actions:
            self._message("Há uma operação deste painel em andamento. Aguarde sua conclusão antes de sair. "
                          "Você pode minimizar a janela; as transferências das contas continuam.", warning=True)
            return
        if not unmount:
            self.quit()
            return
        self.running_actions["__shutdown__"] = "Desmontando unidades"
        self.operation_label.set_text("Verificando envios e desmontando as unidades…")
        self._update_details()
        self._update_tray_state()

        def worker():
            try:
                failures = core.stop_all_accounts()
            except Exception as exc:
                failures = [str(exc) or type(exc).__name__]
            GLib.idle_add(self._finish_exit, failures)

        threading.Thread(target=worker, daemon=True).start()

    def _finish_exit(self, failures):
        self.running_actions.pop("__shutdown__", None)
        if self.shutting_down:
            return False
        if not failures:
            self.quit()
            return False
        self.operation_label.set_text("Não foi possível desmontar todas as unidades.")
        self.activate()
        self._update_tray_state()
        self._message("O indicador continua aberto. Confira as contas que não puderam ser desmontadas:\n\n"
                      + "\n".join(failures), warning=True)
        return False

    def _selected_slug(self):
        model, treeiter = self.tree.get_selection().get_selected()
        return model[treeiter][0] if treeiter is not None else None

    def _update_details(self):
        slug = self._selected_slug()
        for button in self.buttons:
            button.set_sensitive(bool(slug) and slug not in self.running_actions
                                 and not self._mount_batch_in_progress())
        if not slug:
            self.detail_label.set_text("Selecione uma conta. Use Adicionar conta Google para conectar outra conta.")
            self.path_label.set_text("")
            return
        info = self.accounts.get(slug, {})
        status = self.statuses.get(slug, {})
        message = status.get("message", "Consultando estado…")
        detail = status.get("detail", "")
        if slug in self.running_actions:
            message = self.running_actions[slug] + "…"
        self.detail_label.set_text(message + ("\n" + detail if detail else ""))
        self.path_label.set_text("Pasta: " + str(info.get("mount", "—")))

    def _selected_action(self, title, operation, **kwargs):
        slug = self._selected_slug()
        if slug:
            self._action(slug, title, operation, **kwargs)

    def _mount_batch_in_progress(self):
        return "__startup__" in self.running_actions or "__shutdown__" in self.running_actions

    def _action(self, slug, title, operation, show_success=False, text_title=None):
        if self._mount_batch_in_progress():
            return
        if slug in self.running_actions:
            self._message("Já existe uma operação em andamento para esta conta.")
            return
        self.running_actions[slug] = title
        label = self.accounts.get(slug, {}).get("label", slug)
        self.operation_label.set_text(f"{title}…" if slug == "__startup__" else f"{label}: {title}…")
        self._update_details()
        self._update_tray_state()

        def worker():
            try:
                output = operation(slug)
                error = None
            except Exception as exc:
                output = None
                error = str(exc) or type(exc).__name__
            GLib.idle_add(self._action_finished, slug, title, output, error, show_success, text_title)
        threading.Thread(target=worker, daemon=True).start()

    def _action_finished(self, slug, title, output, error, show_success, text_title):
        self.running_actions.pop(slug, None)
        if self.shutting_down:
            return False
        if error:
            self.operation_label.set_text(f"{slug}: operação não concluída.")
            self._message(error, warning=True)
        elif text_title:
            self.operation_label.set_text(f"{slug}: {title.lower()} — concluído.")
            self._show_text(text_title, output or "Nenhuma informação disponível.")
        else:
            self.operation_label.set_text(str(output) if output else f"{slug}: operação concluída.")
            if show_success and output:
                self._message(str(output))
        self._update_details()
        self._update_tray_state()
        self.poll()
        return False

    def _background_global(self, title, operation):
        # Global operations are short launches (terminal or browser), but they
        # remain off the GTK thread in case the desktop launcher blocks.
        key = "__global__"
        if key in self.running_actions or self._mount_batch_in_progress():
            return
        self.running_actions[key] = title
        self.operation_label.set_text(title + "…")
        def worker():
            error = None
            try:
                operation()
            except Exception as exc:
                error = str(exc) or type(exc).__name__
            GLib.idle_add(self._global_finished, error)
        threading.Thread(target=worker, daemon=True).start()

    def _global_finished(self, error):
        self.running_actions.pop("__global__", None)
        if self.shutting_down:
            return False
        if error:
            self._message(error, warning=True)
        self.operation_label.set_text(f"Mint Drive {core.VERSION}")
        return False

    def _add_account(self):
        self._background_global("Abrindo assistente de conta", lambda: core.launch_terminal(["add"]))

    def _reconnect(self):
        slug = self._selected_slug()
        if slug:
            self._action(slug, "Abrindo assistente de reconexão", lambda s: core.launch_terminal(["reconnect", s]))

    def _open_web(self):
        slug = self._selected_slug()
        if slug and hasattr(core, "open_web"):
            self._action(slug, "Abrindo Google Drive no navegador", core.open_web)
            return
        # Fallback lets Google choose the web account without guessing an index.
        def launch():
            if not webbrowser.open("https://drive.google.com/"):
                raise RuntimeError("Não foi possível abrir o navegador padrão. Acesse https://drive.google.com/.")
        self._background_global("Abrindo Google Drive no navegador", launch)

    def _message(self, message, warning=False):
        dialog = Gtk.MessageDialog(
            transient_for=self.window, modal=True,
            message_type=Gtk.MessageType.WARNING if warning else Gtk.MessageType.INFO,
            buttons=Gtk.ButtonsType.OK,
            text="Mint Drive")
        dialog.format_secondary_text(str(message))
        dialog.run()
        dialog.destroy()

    def _show_text(self, title, body):
        window = Gtk.Window(title=title + " — Mint Drive", transient_for=self.window)
        window.set_default_size(860, 520)
        window.set_destroy_with_parent(True)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_border_width(12)
        window.add(box)
        scroll = Gtk.ScrolledWindow()
        view = Gtk.TextView()
        view.set_editable(False)
        view.set_cursor_visible(True)
        view.set_monospace(True)
        view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        view.get_buffer().set_text(str(body))
        scroll.add(view)
        box.pack_start(scroll, True, True, 0)
        close = Gtk.Button.new_with_label("Fechar")
        close.connect("clicked", lambda *_: window.destroy())
        box.pack_end(close, False, False, 0)
        window.show_all()

    def _settings_dialog(self):
        try:
            enabled = core.autostart_enabled()
            visible = core.desktop_shortcuts_visible()
        except (core.DriveError, OSError) as exc:
            self._message(str(exc), warning=True)
            return
        dialog = Gtk.Dialog(title="Configurações do Mint Drive", transient_for=self.window, modal=True)
        dialog.add_buttons("Cancelar", Gtk.ResponseType.CANCEL, "Salvar", Gtk.ResponseType.OK)
        content = dialog.get_content_area()
        content.set_border_width(16)
        content.set_spacing(10)
        autostart = Gtk.CheckButton.new_with_label("Iniciar o Mint Drive ao entrar no computador")
        autostart.set_active(enabled)
        desktop = Gtk.CheckButton.new_with_label("Exibir atalhos do Google Drive na área de trabalho")
        desktop.set_active(visible)
        content.pack_start(autostart, False, False, 0)
        content.pack_start(desktop, False, False, 0)
        dialog.show_all()
        response = dialog.run()
        start, show = autostart.get_active(), desktop.get_active()
        dialog.destroy()
        if response == Gtk.ResponseType.OK:
            self._action("__global__", "Salvando configurações",
                         lambda _: core.set_preferences(start, show), show_success=True)

    def _rename_dialog(self):
        slug = self._selected_slug()
        if not slug or slug in self.running_actions:
            return
        dialog = Gtk.Dialog(title="Editar nome da unidade", transient_for=self.window, modal=True)
        dialog.add_buttons("Cancelar", Gtk.ResponseType.CANCEL, "Salvar", Gtk.ResponseType.OK)
        dialog.set_default_response(Gtk.ResponseType.OK)
        content = dialog.get_content_area()
        content.set_border_width(16)
        content.set_spacing(8)
        content.pack_start(Gtk.Label(label="Nome exibido no Mint Drive e no atalho da área de trabalho"), False, False, 0)
        entry = Gtk.Entry()
        entry.set_text(self.accounts[slug].get("label", slug))
        entry.set_max_length(100)
        entry.set_activates_default(True)
        content.pack_start(entry, False, False, 0)
        dialog.show_all()
        response = dialog.run()
        label = entry.get_text()
        dialog.destroy()
        if response == Gtk.ResponseType.OK:
            self._action(slug, "Salvando nome", lambda account: core.rename_account(account, label),
                         show_success=True)

    def _offline_dialog(self):
        slug = self._selected_slug()
        if not slug or slug in self.running_actions:
            return
        dialog = Gtk.Dialog(title="Baixar cópia local", transient_for=self.window,
                            modal=True)
        dialog.add_buttons("Cancelar", Gtk.ResponseType.CANCEL,
                           "Baixar cópia", Gtk.ResponseType.OK)
        dialog.set_default_size(660, 340)
        content = dialog.get_content_area()
        content.set_spacing(12)
        content.set_border_width(16)
        label = Gtk.Label(
            label="Cria uma cópia independente para consulta offline. Alterações nesta cópia "
                  "não serão enviadas ao Google Drive. Não é uma pasta sincronizada. "
                  "O download precisa terminar antes de você ficar sem conexão.")
        label.set_line_wrap(True)
        label.set_xalign(0)
        content.pack_start(label, False, False, 0)
        relative_label = Gtk.Label(label="Arquivo ou pasta dentro desta conta:")
        relative_label.set_xalign(0)
        content.pack_start(relative_label, False, False, 0)
        relative = Gtk.Entry()
        relative.set_placeholder_text("Ex.: Pesquisa/Artigos ou Pesquisa/relatorio.pdf")
        content.pack_start(relative, False, False, 0)
        parent_label = Gtk.Label(label="Pasta local onde a cópia será criada:")
        parent_label.set_xalign(0)
        content.pack_start(parent_label, False, False, 0)
        chooser = Gtk.FileChooserButton(title="Escolher destino local", action=Gtk.FileChooserAction.SELECT_FOLDER)
        chooser.set_current_folder(str(pathlib.Path.home()))
        content.pack_start(chooser, False, False, 0)
        name_label = Gtk.Label(label="Nome de uma pasta nova para receber a cópia:")
        name_label.set_xalign(0)
        content.pack_start(name_label, False, False, 0)
        name = Gtk.Entry()
        name.set_text("Copia-Drive-" + slug + "-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S"))
        content.pack_start(name, False, False, 0)
        dialog.show_all()
        response = dialog.run()
        rel = relative.get_text().strip()
        destination_parent = chooser.get_filename()
        new_name = name.get_text().strip()
        dialog.destroy()
        if response != Gtk.ResponseType.OK:
            return
        if not rel:
            self._message("Informe um arquivo ou uma pasta. Para evitar um download acidental "
                          "de toda a conta, este painel exige um caminho específico.", warning=True)
            return
        if not destination_parent or not new_name or new_name in (".", "..") or "/" in new_name or "\x00" in new_name:
            self._message("Escolha uma pasta local e um nome simples para a nova pasta da cópia.", warning=True)
            return
        destination = str(pathlib.Path(destination_parent) / new_name)
        self._action(slug, "Baixando cópia local",
                     lambda s: core.offline_copy(s, rel, destination), show_success=True)

    def _periodic_poll(self):
        if not self.poll_busy:
            self.poll()
        return not self.shutting_down

    def poll(self):
        if self.shutting_down:
            return False
        if self.poll_busy:
            self.refresh_pending = True
            return True
        self.poll_busy = True

        def worker():
            error = None
            accounts = []
            statuses = {}
            try:
                accounts = core.list_accounts()
                for account in accounts:
                    slug = account["slug"]
                    try:
                        statuses[slug] = core.account_status(slug)
                    except Exception as exc:
                        statuses[slug] = {
                            "slug": slug, "label": account.get("label", slug),
                            "state": "error", "mounted": False,
                            "message": "Não foi possível consultar o estado",
                            "detail": str(exc), "online": None,
                        }
            except Exception as exc:
                error = str(exc)
            GLib.idle_add(self._poll_finished, accounts, statuses, error)
        threading.Thread(target=worker, daemon=True).start()
        return True

    def _poll_finished(self, accounts, statuses, error):
        self.poll_busy = False
        if self.shutting_down:
            return False
        if self.refresh_pending:
            self.refresh_pending = False
            self.poll()
        if error:
            self.operation_label.set_text("Erro ao listar contas: " + error)
            return False
        self.accounts = {item["slug"]: item for item in accounts}
        self.statuses = statuses
        existing = {row[0]: row.iter for row in self.model}
        for slug in list(existing):
            if slug not in self.accounts:
                self.model.remove(existing[slug])
        for slug, account in sorted(self.accounts.items()):
            status = statuses.get(slug, {})
            count = status.get("queued", 0)
            sending = status.get("uploading", 0)
            online = status.get("online")
            connection = "—"
            if status.get("mounted"):
                connection = {True: "Verificada", False: "Sem confirmação", None: "Verificando…"}.get(online, "—")
            limit = status.get("cache_limit")
            # core returns bytes. size is GiB in the persisted account settings.
            if limit is None:
                limit = int(account.get("size", 0)) * (1024 ** 3)
            row_values = [slug, account.get("label", slug),
                          status.get("message", "Consultando…"),
                          human_bytes(status.get("cache_bytes", 0)) + " / " + human_bytes(limit),
                          f"Fila: {count} · ativos: {sending}", connection]
            if slug in existing:
                treeiter = existing[slug]
                for index, value in enumerate(row_values):
                    self.model.set_value(treeiter, index, value)
            else:
                self.model.append(row_values)
        if not self._selected_slug() and self.model.get_iter_first() is not None:
            # Selection survives updates. Select the first row only on initial
            # load or when the previously selected account has disappeared.
            self.tree.get_selection().select_iter(self.model.get_iter_first())
        self._rebuild_tray()
        self._update_tray_state()
        self._update_details()
        return False

    def _update_tray_state(self):
        attention = False
        active = False
        for slug, (parent, state_item) in self.account_menu_labels.items():
            status = self.statuses.get(slug, {})
            message = status.get("message", "Consultando estado…")
            state_item.set_label(message)
            parent.set_label(self.accounts[slug].get("label", slug) + " — " + message)
            state_item.set_tooltip_text(status.get("detail", ""))
            for item in self.account_menu_actions.get(slug, ()):
                item.set_sensitive(slug not in self.running_actions and not self._mount_batch_in_progress())
            attention |= status.get("state") in ("error", "warning", "offline", "failed", "blocked")
            active |= bool(status.get("queued") or status.get("uploading"))
        icon = core.google_drive_icon(transferring=True) if active else ("dialog-warning" if attention else core.google_drive_icon())
        summary = "Mint Drive — " + ("envios em andamento ou na fila" if active else "painel de contas")
        if attention:
            summary += " · verificar avisos"
        if self.indicator is not None:
            try:
                self.indicator.set_icon_full(icon, summary)
            except AttributeError:
                self.indicator.set_icon(icon)
        if self.legacy_icon is not None:
            if os.path.isabs(icon):
                self.legacy_icon.set_from_file(icon)
            else:
                self.legacy_icon.set_from_icon_name(icon)
            self.legacy_icon.set_tooltip_text(summary)


def main(argv=None):
    if not os.environ.get("DISPLAY") and not os.environ.get("WAYLAND_DISPLAY"):
        print("Abra o Mint Drive dentro da sessão gráfica do Linux Mint.", file=sys.stderr)
        return 1
    application = MintDriveApplication()
    return application.run(sys.argv if argv is None else argv)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        traceback.print_exc()
        raise SystemExit(1)
MINT_DRIVE_GUI_SOURCE

cat > "$MINT_DRIVE_STAGE/mint_drive_selfcheck.py" <<'MINT_DRIVE_PREFLIGHT_SOURCE'
#!/usr/bin/python3
"""Local FUSE/RC preflight. Uses ONLY disposable local directories, no Google."""
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import tempfile
import time
import base64

import mint_drive as core


def main(executable):
    if not Path("/dev/fuse").exists():
        raise core.DriveError("/dev/fuse não está disponível. Reinicie o Mint após instalar FUSE, se necessário.")
    fd = os.open("/dev/fuse", os.O_RDWR)
    os.close(fd)
    process = None
    dir_fd = None
    folder = Path(tempfile.mkdtemp(prefix="mint-drive-preflight-"))
    folder.chmod(0o700)
    remote = folder / "origem-local"
    mount = folder / "montagem"
    cache = folder / "cache"
    remote.mkdir(); mount.mkdir(); cache.mkdir()
    sock = folder / "controle.sock"
    conf = folder / "rclone.conf"
    conf.write_text("")
    password = secrets.token_urlsafe(32)
    def stop(_signum, _frame):
        raise core.DriveError("Pré-teste local interrompido; dados temporários serão removidos.")
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    def api(method, password_value=password):
        conn = core.UnixHTTPConnection(sock, timeout=4)
        auth = base64.b64encode(("preflight:" + password_value).encode()).decode()
        try:
            conn.request("POST", "/" + method, b"{}", {"Authorization": "Basic " + auth, "Content-Type": "application/json"})
            response = conn.getresponse()
            data = response.read()
            if response.status != 200:
                raise core.DriveError("O controle local não respondeu com autenticação válida.")
            return json.loads(data)
        finally:
            conn.close()
    try:
        dir_fd = os.open(mount, os.O_RDONLY | os.O_DIRECTORY)
        env = core.rclone_env({"RCLONE_RC_USER": "preflight", "RCLONE_RC_PASS": password})
        env.pop("NOTIFY_SOCKET", None)
        command = [str(executable), "--config", str(conf), "mount", str(remote), str(mount),
                   "--cache-dir", str(cache), "--vfs-cache-mode", "full", "--vfs-write-back", "1s",
                   "--vfs-cache-min-free-space", "1M", "--poll-interval", "0", "--umask", "077",
                   "--rc", "--rc-addr", "unix://" + str(sock), "--devname", "mint-drive-preflight", "--log-level", "NOTICE"]
        with (folder / "service.log").open("w+") as log:
            process = subprocess.Popen(command, env=env, stdout=log, stderr=log)
            deadline = time.monotonic() + 25
            while not core.mount_info(mount):
                if process.poll() is not None or time.monotonic() > deadline:
                    log.flush(); log.seek(0)
                    raise core.DriveError("Pré-teste de montagem FUSE falhou:\n" + log.read()[-2000:])
                time.sleep(.2)
            # Test the hidden-directory guard before any account is installed.
            os.fchmod(dir_fd, 0o500)
            content = "Teste local Mint Drive — acentuação e dados completos\n".encode() * 100
            target = mount / "arquivo de teste.txt"
            target.write_bytes(content)
            if target.read_bytes() != content:
                raise core.DriveError("Leitura de cache diferente do conteúdo gravado.")
            deadline = time.monotonic() + 20
            backend_file = remote / target.name
            while True:
                if time.monotonic() > deadline:
                    raise core.DriveError("O arquivo de teste não chegou ao armazenamento local de destino.")
                stats = api("vfs/stats")["diskCache"]
                if backend_file.exists() and backend_file.read_bytes() == content and not stats["uploadsQueued"] and not stats["uploadsInProgress"]:
                    break
                time.sleep(.2)
            try:
                api("vfs/stats", password + "-incorreta")
            except core.DriveError:
                pass
            else:
                raise core.DriveError("O controle local aceitou uma senha incorreta.")
            core.run(["fusermount3", "-u", "--", str(mount)], timeout=10)
            process.wait(timeout=15)
            if os.access(mount, os.W_OK):
                raise core.DriveError("A proteção contra gravação na pasta desmontada não funcionou.")
        print("Pré-teste local OK: FUSE, leitura/escrita, cache, envio, socket Unix autenticado e pasta desmontada protegida.")
    finally:
        if process and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        if core.mount_info(mount):
            subprocess.run(["fusermount3", "-uz", "--", str(mount)], timeout=10, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if dir_fd is not None:
            os.fchmod(dir_fd, 0o700)
            os.close(dir_fd)
        if not core.mount_info(mount):
            import shutil
            shutil.rmtree(folder)
        else:
            print("Não foi possível desmontar a pasta temporária: " + str(mount), file=sys.stderr)


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]).resolve())
    except (core.DriveError, OSError, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
MINT_DRIVE_PREFLIGHT_SOURCE

cat > "$MINT_DRIVE_STAGE/LEIA-ME_Mint_Drive.md" <<'MINT_DRIVE_GUIDE_SOURCE'
# Mint Drive 2.1 — Google Drive no Linux Mint

Revisão de 13 de dezembro de 2026. Cliente independente, baseado no Rclone; não é um produto oficial do Google. Objetivo: aproximar o uso cotidiano do modo **streaming** do Google Drive para desktop, com várias contas e cache local persistente.

## Instalar ou atualizar

Baixe o instalador e abra o Terminal na pasta onde foi salvo. Execute como seu usuário normal:

```bash
bash instalar_google_drive_mint.sh
```

Não coloque `sudo` antes desse comando. O próprio instalador pedirá a senha administrativa para instalar dependências pelo APT. O programa, suas contas e seus serviços serão instalados somente para o usuário que iniciou o script. Outro usuário do mesmo computador precisará configurar suas próprias contas.

O destino principal é Linux Mint Cinnamon com systemd, Python 3.10 ou posterior, GTK 3 e FUSE 3. O instalador aceita processadores x86-64 e ARM64, mas os testes do pacote foram feitos em x86-64. É necessária internet para baixar o Rclone e os pacotes. A autenticação normalmente abre o navegador da própria máquina; em acesso remoto, siga o assistente oficial do Rclone.

A versão do Rclone fixada neste pacote é **1.76.1**, usada nos testes. O arquivo é obtido do servidor oficial, e seu SHA-256 é conferido contra o manifesto oficial antes de executar o binário. O Rclone instalado pelo aplicativo fica dentro do diretório do próprio usuário, sem substituir o Rclone global do computador. O hash verifica consistência do download com o manifesto obtido por HTTPS; não constitui uma auditoria independente do fornecedor.

Antes de substituir o programa, o instalador executa um teste descartável, inteiramente local, de FUSE, leitura e escrita via cache, envio ao destino local, autenticação do controle por socket Unix e proteção da pasta desmontada. Não usa a conta Google nem cria arquivos na nuvem nesse teste. Se o pré-teste falhar, o programa anterior não é substituído; as dependências APT já instaladas permanecem.

Ao terminar, o menu do instalador permite adicionar uma conta ou abrir o painel. No menu de aplicativos do Mint, procure **Mint Drive**. O painel também inicia no login por padrão. Ao iniciar o Mint Drive, as contas configuradas que estiverem paradas são montadas e a conexão com o Google é verificada em segundo plano. Caso o ambiente não disponibilize bandeja compatível, a janela continua acessível.

## Autorizar a primeira conta

O Rclone documenta a descontinuação de seu Client ID compartilhado durante 2026. Por isso, este programa usa um aplicativo OAuth próprio.

Abra as [instruções oficiais do Rclone](https://rclone.org/drive/#making-your-own-client-id) e o [Google Cloud Console](https://console.cloud.google.com/). Crie um projeto, habilite a **Google Drive API**, configure a tela de consentimento e crie uma credencial **OAuth Client ID / Desktop app**. No assistente do Mint Drive, informe o Client ID e o Client Secret; o segredo é digitado sem aparecer no terminal. A senha da sua conta Google é informada somente na página do Google.

Uma aplicação externa deixada no modo **Testing** pode produzir autorizações que expiram em sete dias. A publicação da aplicação para uso pessoal e a eventual verificação devem seguir as instruções atuais do Google/Rclone. Em uma conta da USP ou de outra organização, o administrador pode restringir aplicativos externos; o script não altera essas políticas. Um aplicativo configurado como interno só atende às contas autorizadas daquela organização.

O assistente já cria o remote interno `drive` e seleciona o escopo de acesso completo aos arquivos do Drive. Quando o Rclone perguntar sobre usar navegador local, escolha Sim se estiver na própria máquina. Para o **Meu Drive**, responda Não à seleção de Shared Drive. Um Drive compartilhado também pode ser escolhido pelo assistente do Rclone, mas deve ter seu próprio perfil/ponto de montagem.

Depois da autorização, o programa consulta o identificador da conta via API do Google. Só então grava a configuração definitiva e inicia o serviço. Se você cancelar ou a autorização falhar, execute **Adicionar conta Google** novamente; as demais contas continuam independentes.

## Adicionar duas, três ou mais contas

No painel, clique em **Adicionar conta Google**. Escolha um nome curto diferente, por exemplo `pessoal`, `usp` ou `pesquisa`. Você pode reutilizar o mesmo aplicativo OAuth quando ele permitir o acesso às contas escolhidas. Reutilizar o aplicativo não reutiliza o login: cada perfil recebe seu próprio token, configuração, serviço, cache e socket de controle.

Por padrão, as pastas são:

| Perfil | Pasta |
|---|---|
| pessoal | `~/GoogleDrive/pessoal` |
| usp | `~/GoogleDrive/usp` |
| pesquisa | `~/GoogleDrive/pesquisa` |

O Nemo recebe um favorito para cada conta. O painel e o menu da bandeja mostram os perfis juntos. Não é necessário executar APT nem reinstalar o Rclone para acrescentar contas.

O programa evita criar simultaneamente dois perfis novos para a mesma conta e a mesma raiz quando a identidade já está registrada. Isso reduz conflitos de edição entre montagens independentes. Uma conta e um Drive compartilhado diferente podem ter perfis separados.

## Como os arquivos se comportam

Arquivos abertos na pasta montada são baixados conforme o uso. Gravações passam por cache local e são enviadas pelo Rclone após fechar o arquivo e aguardar aproximadamente cinco segundos. A presença do arquivo no Nemo ou o fim de um `Salvar` não provam que o envio já terminou. Antes de desligar, feche os arquivos e confira o painel e a atividade recente.

O padrão é 200 GiB de cache **por conta**, ajustável na criação. Não há reserva antecipada desse espaço. A retenção por inatividade é de até 30 dias; a política de tamanho ou de espaço livre pode remover arquivos limpos antes disso. Arquivos abertos e dados ainda não enviados podem fazer o limite desejado ser excedido. O espaço mínimo desejado é calculado na criação, limitado a 50 GiB. Esses valores não são cotas rígidas.

As alterações remotas são consultadas aproximadamente a cada 30 segundos, sujeitas à resposta da API e à conectividade. O cache de diretórios expira em cinco minutos. **Atualizar pasta raiz** pede uma atualização apenas da raiz; não faz uma varredura recursiva de toda a conta.

Documentos nativos Google Docs, Sheets e Slides aparecem como links HTML e são abertos no navegador. Eles não viram automaticamente documentos Office editáveis no disco. Arquivos convencionais, como PDF, DOCX e imagens, são acessados como arquivos da pasta montada.

A opção de lixeira do Drive permanece habilitada. Excluir pela montagem é uma alteração remota, normalmente enviada à lixeira conforme as permissões e o suporte do Drive; não é apenas uma exclusão local. O programa não faz deduplicação automática, não esvazia a lixeira e não converte nomes por conta própria.

## Estados que aparecem no painel

| Estado | Significado |
|---|---|
| Conta parada | Não há montagem confirmada. Use Iniciar montagem. |
| Montado · verificando conexão | O sistema de arquivos existe; a consulta ao Google ainda não terminou. |
| Conectado · sem envios pendentes conhecidos | A consulta recente ao Google funcionou e a fila conhecida está vazia. Um editor pode ainda manter um arquivo aberto. |
| Alterações aguardando envio / Enviando alterações | Há dados na fila ou em transferência. |
| Envio falhou · nova tentativa pendente | Há registro de tentativa malsucedida na fila do VFS. |
| Montado · conexão não confirmada | A montagem existe, mas a consulta ao Google falhou ou excedeu o prazo. Pode ser rede, token ou serviço. |
| Atenção: erro de envio ou espaço insuficiente | Há problema atual reportado pelo cache. Confira Atividade e Diagnóstico. |

A verificação de conexão é periódica, não contínua. O painel evita a expressão “todos os arquivos sincronizados”, que seria mais forte do que a informação disponível. Erros históricos do Rclone não são tratados, por si só, como um erro atual permanente.

**Sair do indicador e desmontar unidades** aplica a desmontagem segura a todas as contas. Se alguma falhar, o indicador continua aberto e mostra quais precisam de atenção. Fechar apenas a janela do painel mantém as montagens. **Desmontar com segurança** verifica a fila, espera o intervalo de envio e pede uma desmontagem normal ao kernel. Se houver envios pendentes ou uma pasta/arquivo em uso, a ação recusa a parada. Feche editores e terminais posicionados dentro do Drive e tente novamente. Isso não cria um bloqueio global ao desligamento do computador: o sistema operacional ainda pode encerrar a sessão ou desligar.

## Internet ausente e cópias offline

O cache VFS não é um mecanismo de fixação permanente. Ele pode conter apenas trechos de um arquivo, e a disponibilidade das pastas também depende de metadados. Não é seguro prometer que uma conta inteira ou um arquivo acessado anteriormente estarão disponíveis offline após reiniciar.

Use **Baixar cópia local** para uma cópia completa e independente de uma pasta ou arquivo específico. O download cria um diretório novo, sem substituir trabalhos locais existentes. Documentos Google são exportados para formatos usuais quando o backend permite. Espere a conclusão antes de ficar sem internet. **Alterações feitas nessa cópia não voltam automaticamente à nuvem.** Não há sincronização bidirecional offline automática neste pacote.

O cache interno não deve ser copiado como se fosse um conjunto de arquivos completos nem apagado para “resolver” uma fila. Para contas novas, ele fica em `~/.local/share/mint-drive-data/CONTA/cache`, fora da pasta genérica de limpeza de cache. Contas da versão anterior mantêm seu caminho antigo para não perder a associação dos envios pendentes.

## Atualizar a versão anterior e reconectar

Execute o novo instalador usando o mesmo usuário do Mint. Ele preserva arquivos de credenciais, diretórios de cache e caminhos de montagem existentes. Montagens que já estavam ativas continuam em execução; o novo serviço será usado no próximo início da conta. Isso evita interromper gravações abertas durante a atualização. Ícones antigos que já estejam executando podem permanecer até encerrar a sessão.

Se quiser aplicar o novo serviço imediatamente, feche seus arquivos, use **Desmontar com segurança** e depois **Iniciar montagem**. Se a fila não esvaziar, consulte a atividade; não apague o cache nem force a desmontagem.

**Reconectar conta** abre um login temporário e compara o identificador Google e a raiz com os dados originais antes de substituir o token. Se você escolher outra conta, a substituição é recusada, preservando o perfil/cache antigo. Para um login diferente, use Adicionar conta.

Na versão antiga não havia registro da identidade Google. Se o token antigo ainda funcionar, a identidade é obtida antes da reconexão. Se ele já estiver inválido, o aplicativo não tem prova de que uma nova autenticação corresponde ao cache antigo. Nesse caso, conserva tudo e orienta criar um perfil novo; a recuperação dos envios antigos exige análise específica. Esse limite evita enviar dados de uma conta para outra por engano.

## Organização e comandos de diagnóstico

O programa fica em `~/.local/share/mint-drive`; os perfis e tokens, em `~/.config/mint-drive/CONTA`. Esses arquivos são privados do usuário. O controle local novo utiliza um socket Unix por conta dentro da sessão, com diretório privado e senha adicional; não abre uma porta de rede. O serviço de usuário inicia ao entrar na sessão. Ele não habilita `linger` nem configura um servidor que opere após o logout.

Para consultar uma conta pelo terminal:

```bash
python3 ~/.local/share/mint-drive/mint_drive.py status pessoal
python3 ~/.local/share/mint-drive/mint_drive.py diagnostics pessoal
```

Para acrescentar ou reconectar uma conta pelo terminal:

```bash
python3 ~/.local/share/mint-drive/mint_drive.py add
python3 ~/.local/share/mint-drive/mint_drive.py reconnect pessoal
```

Se uma conta não montar, consulte Diagnóstico. Token inválido pode exigir reconexão; diretório local não vazio exige mover manualmente esses arquivos para outra pasta. O aplicativo nunca monta deliberadamente por cima de arquivos locais. A pasta vazia subjacente fica sem permissão de escrita enquanto protegida; isso reduz gravações acidentais após a desmontagem. Não mude permissões da pasta enquanto o Drive estiver montado.

Os relatórios omitem linhas que aparentam conter credenciais, mas podem mostrar nomes e caminhos de arquivos. Revise o diagnóstico antes de compartilhá-lo.

Para impedir a montagem automática de uma conta no login, desative a abertura automática do Mint Drive em Configurações, desmonte a conta pelo painel e execute:

```bash
systemctl --user disable mint-drive@pessoal.service
```

Isso preserva o perfil, o cache e os dados remotos. Para voltar a ativá-lo no login, use `systemctl --user enable mint-drive@pessoal.service`. O botão Iniciar monta a conta na sessão atual. Abrir o Mint Drive em um novo processo também tenta montar todas as contas configuradas. Não há exclusão automática de contas/cache nem desinstalação destrutiva.

## Limites e validação

O Rclone não implementa todos os comportamentos do cliente oficial. Não há ícones individuais de sincronização no Nemo, fixação offline bidirecional equivalente, resolução inteligente de conflitos de dois computadores nem garantia de que um arquivo aberto por longo tempo já tenha sido enviado. Não use a montagem como disco de bancos de dados ativos, imagens de máquinas virtuais ou arquivos científicos abertos simultaneamente por processos que dependam de bloqueios distribuídos.

Foram executados testes unitários de isolamento, erros de configuração, migração, preservação de cache, travas, fila, reconexão com identidade errada, proteção de caminhos e estados do painel. Também foram realizados oito cenários com o Rclone 1.76.1 real, VFS Full e backend local via WebDAV: leitura/escrita, envio, isolamento, renomeação/exclusão, autenticação, upload em andamento, falha de backend/recuperação e reinício com pendência.

O executor não disponibilizou FUSE nem sockets Unix para esses testes. A integração real foi executada explicitamente por TCP local autenticado; isso não valida o transporte Unix usado pelo aplicativo. Testes gráficos dependentes de display foram marcados como não executados. Não houve autenticação em conta Google do usuário nem teste completo em um Mint instalado. O pré-teste do instalador existe para verificar os componentes locais no destino, e a criação de cada conta valida acesso e identidade no Google antes de ativá-la.

O pacote de auditoria inclui fontes e testes. Para extrair os fontes do próprio instalador sem instalar, baixar programas ou usar sudo:

```bash
bash instalar_google_drive_mint.sh --extract ./mint-drive-fontes
```

A extração exige uma pasta nova. Esse comando é útil para revisão; a instalação normal continua sendo apenas o primeiro comando deste guia.

## Fontes primárias

- [Rclone mount e cache VFS](https://rclone.org/commands/rclone_mount/)
- [Backend Google Drive e OAuth](https://rclone.org/drive/)
- [API de controle remoto e segurança](https://rclone.org/rc/)
- [Google Drive API: about.get](https://developers.google.com/workspace/drive/api/reference/rest/v3/about/get)
- [Google Drive API: identidade User](https://developers.google.com/workspace/drive/api/reference/rest/v3/User)
MINT_DRIVE_GUIDE_SOURCE

cat > "$MINT_DRIVE_STAGE/google-drive.svg" <<'MINT_DRIVE_GOOGLE_ICON'
<svg width="800" height="741.3696" fill="none" xmlns="http://www.w3.org/2000/svg" xmlns:svg="http://www.w3.org/2000/svg">
  <mask id="a" width="168" height="154" x="12" y="18" maskUnits="userSpaceOnUse">
    <path fill="#fff" d="M63.09 37c14.626-25.333 51.193-25.334 65.819 0l45.033 78c14.626 25.334-3.657 57.001-32.91 57.001H50.967c-29.253 0-47.536-31.667-32.91-57.001Z"/>
  </mask>
  <g mask="url(#a)" transform="matrix(4.8140532,0,0,4.8140532,-62.146701,-86.652356)">
    <path fill="url(#b)" d="M206.905 172.02h-91.888l-19.015-32.934 45.944-79.578Z"/>
    <path fill="url(#c)" d="M-14.919 172.006 50.04 59.494v.002L31.032 92.422h38.02L115 172.004l-129.918.001Z"/>
    <path fill="url(#d)" d="M96.007-20.085 141.954 59.5l-19.011 32.928H31.048Z"/>
  </g>
  <defs>
    <linearGradient id="b" x1="193.6" x2="103.09" y1="165.6" y2="111.21" gradientUnits="userSpaceOnUse">
      <stop offset=".09" stop-color="#ffe921"/>
      <stop offset="1" stop-color="#fec700"/>
    </linearGradient>
    <linearGradient id="c" x1="114.4" x2="15.53" y1="181.61" y2="121.8" gradientUnits="userSpaceOnUse">
      <stop offset=".15" stop-color="#a9a8ff"/>
      <stop offset=".33" stop-color="#6d97ff"/>
      <stop offset=".48" stop-color="#3186ff"/>
    </linearGradient>
    <linearGradient id="d" x1="128.88" x2="28.7" y1="37.88" y2="84.64" gradientUnits="userSpaceOnUse">
      <stop offset=".55" stop-color="#0ebc5f"/>
      <stop offset=".85" stop-color="#78c9ff"/>
    </linearGradient>
  </defs>
</svg>
MINT_DRIVE_GOOGLE_ICON

if [[ ${1:-} == '--extract' ]]; then
    mkdir -m 700 -- "$2"
    cp -- "$MINT_DRIVE_STAGE/mint_drive.py" "$MINT_DRIVE_STAGE/mint_drive_gui.py" \
       "$MINT_DRIVE_STAGE/mint_drive_selfcheck.py" "$MINT_DRIVE_STAGE/LEIA-ME_Mint_Drive.md" \
       "$MINT_DRIVE_STAGE/google-drive.svg" "$2/"
    printf 'Fontes extraídos para: %s\nNenhum programa foi instalado.\n' "$2"
    exit 0
fi
printf '\n%s\n' '=== Mint Drive 2.1 — instalação e atualização ===' 'Dependências ausentes serão instaladas pelo APT; as contas continuam privadas deste usuário.'
MINT_DRIVE_REQUIRED=(fuse3 curl ca-certificates python3 python3-gi gir1.2-gtk-3.0 xdg-utils psmisc)
MINT_DRIVE_MISSING=()
for package in "${MINT_DRIVE_REQUIRED[@]}"; do
    if [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null) != 'install ok installed' ]]; then
        MINT_DRIVE_MISSING+=("$package")
    fi
done
if (( ${#MINT_DRIVE_MISSING[@]} )); then
    command -v sudo >/dev/null || { printf 'Dependências ausentes: %s\n' "${MINT_DRIVE_MISSING[*]}" >&2; exit 1; }
    sudo apt-get update
    sudo apt-get install -y --no-remove "${MINT_DRIVE_MISSING[@]}"
    if apt-cache show gir1.2-ayatanaappindicator3-0.1 >/dev/null 2>&1; then
        if ! sudo apt-get install -y --no-remove gir1.2-ayatanaappindicator3-0.1; then
            printf '%s\n' 'Indicador Ayatana indisponível. O painel continuará acessível e tentará a bandeja alternativa.'
        fi
    fi
else
    printf '%s\n' 'Dependências obrigatórias já instaladas. Pulando a etapa do APT.'
fi
/usr/bin/python3 - <<'MINT_DRIVE_VERIFY_PYTHON'
import sys
if sys.version_info < (3, 10):
    raise SystemExit('É necessário Python 3.10 ou mais novo (Mint com base Ubuntu 22.04 ou posterior).')
import gi
gi.require_version('Gtk','3.0')
from gi.repository import Gtk
print('Python e GTK disponíveis.')
MINT_DRIVE_VERIFY_PYTHON
case "$(uname -m)" in
    x86_64|amd64) MINT_DRIVE_ARCH=amd64 ;;
    aarch64|arm64) MINT_DRIVE_ARCH=arm64 ;;
    *) printf '%s\n' 'Arquitetura não contemplada: este pacote aceita x86-64 e ARM64.' >&2; exit 1 ;;
esac
MINT_DRIVE_ARCHIVE="rclone-${RCLONE_RELEASE}-linux-${MINT_DRIVE_ARCH}.zip"
MINT_DRIVE_URL="https://downloads.rclone.org/${RCLONE_RELEASE}"
printf '\nBaixando Rclone %s do servidor oficial...\n' "$RCLONE_RELEASE"
curl --fail --show-error --silent --location --retry 3 --connect-timeout 15 --max-time 300 \
    --proto '=https' --tlsv1.2 "$MINT_DRIVE_URL/$MINT_DRIVE_ARCHIVE" -o "$MINT_DRIVE_STAGE/rclone.zip"
curl --fail --show-error --silent --location --retry 3 --connect-timeout 15 --max-time 60 \
    --proto '=https' --tlsv1.2 "$MINT_DRIVE_URL/SHA256SUMS" -o "$MINT_DRIVE_STAGE/SHA256SUMS"
/usr/bin/python3 - "$MINT_DRIVE_STAGE" "$MINT_DRIVE_ARCHIVE" <<'MINT_DRIVE_VERIFY_DOWNLOAD'
from pathlib import Path
import hashlib,re,sys,zipfile
stage=Path(sys.argv[1]); name=sys.argv[2]
entries=[line.split() for line in (stage/'SHA256SUMS').read_text().splitlines()]
matches=[line[0].lower() for line in entries if len(line)==2 and line[1].lstrip('*')==name and re.fullmatch(r'[A-Fa-f0-9]{64}',line[0])]
if len(matches)!=1:
    raise SystemExit('Não foi possível identificar o SHA-256 oficial. Instalação interrompida.')
archive=stage/'rclone.zip'
actual=hashlib.sha256(archive.read_bytes()).hexdigest()
if actual!=matches[0]:
    raise SystemExit('SHA-256 diferente do manifesto oficial. O binário não será executado.')
# Extract only the known executable, never arbitrary paths from a zip.
member=name[:-4]+'/rclone'
with zipfile.ZipFile(archive) as bundle:
    (stage/'rclone').write_bytes(bundle.read(member))
(stage/'rclone').chmod(0o700)
print('SHA-256 do Rclone validado.')
MINT_DRIVE_VERIFY_DOWNLOAD
"$MINT_DRIVE_STAGE/rclone" version
"$MINT_DRIVE_STAGE/rclone" mount --help > "$MINT_DRIVE_STAGE/mount-help.txt"
/usr/bin/python3 - "$MINT_DRIVE_STAGE" <<'MINT_DRIVE_VERIFY_SOURCE'
from pathlib import Path
import sys
stage=Path(sys.argv[1])
for filename in ('mint_drive.py','mint_drive_gui.py','mint_drive_selfcheck.py'):
    compile((stage/filename).read_text(encoding='utf-8'),filename,'exec')
help_text=(stage/'mount-help.txt').read_text()
for flag in ('--vfs-cache-min-free-space','--vfs-cache-mode','--devname'):
    if flag not in help_text:
        raise SystemExit('A versão baixada não oferece a opção necessária: '+flag)
print('Fontes e capacidades essenciais verificados.')
MINT_DRIVE_VERIFY_SOURCE
printf '\n%s\n' 'Verificando FUSE, cache e comunicação local com arquivos descartáveis...'
timeout --foreground 100s /usr/bin/python3 "$MINT_DRIVE_STAGE/mint_drive_selfcheck.py" "$MINT_DRIVE_STAGE/rclone"
/usr/bin/python3 "$MINT_DRIVE_STAGE/mint_drive.py" install "$MINT_DRIVE_STAGE"
printf '\n%s\n' 'Abra Mint Drive no menu do Mint. Para adicionar outra conta, use Adicionar conta Google no painel.'
/usr/bin/python3 "$HOME/.local/share/mint-drive/mint_drive.py" manage
