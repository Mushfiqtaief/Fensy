#!/usr/bin/env python3
"""Deploy Fensy Go Control Plane (HTTP + QUIC) to a remote Linux VPS via SSH/SFTP."""

import argparse
import os
import posixpath
import secrets
import sys
from pathlib import Path

import paramiko

WEB_ROOT = Path(__file__).resolve().parent.parent
LOCAL_BIN = WEB_ROOT / "dist" / "fensy-server-linux-amd64"
LOCAL_DOCKERFILE = WEB_ROOT / "Dockerfile"
LOCAL_COMPOSE = WEB_ROOT / "docker-compose.yml"
DEFAULT_REMOTE_DIR = "/opt/fensy-backend"


def parse_server_file(path: Path):
    host = None
    user = "root"
    password = None
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or ":" not in line:
            continue
        k, v = line.split(":", 1)
        key = k.strip().lower()
        val = v.strip()
        if "ip" in key or key == "host":
            host = val
        elif "user" in key:
            user = val
        elif "pass" in key:
            password = val
    if not host or not password:
        raise RuntimeError(f"Could not parse host/password from {path}")
    return host, user, password


def run_ssh(client: paramiko.SSHClient, cmd: str, check: bool = True):
    print(f"$ {cmd}")
    _, stdout, stderr = client.exec_command(cmd, get_pty=False)
    out = stdout.read().decode("utf-8", errors="replace")
    err = stderr.read().decode("utf-8", errors="replace")
    code = stdout.channel.recv_exit_status()
    if out.strip():
        print(out.strip())
    if err.strip():
        print(err.strip(), file=sys.stderr)
    if check and code != 0:
        raise RuntimeError(f"Command failed (exit {code}): {cmd}")
    return code, out, err


def parse_args():
    p = argparse.ArgumentParser(description="Deploy Fensy Control Plane to a VPS.")
    p.add_argument(
        "--server-file",
        default=os.environ.get("FENSY_SERVER_FILE", ""),
        help="Optional path to a text file containing host/user/password.",
    )
    p.add_argument("--host", default=os.environ.get("FENSY_DEPLOY_HOST", ""))
    p.add_argument("--user", default=os.environ.get("FENSY_DEPLOY_USER", "root"))
    p.add_argument("--password", default=os.environ.get("FENSY_DEPLOY_PASSWORD", ""))
    p.add_argument("--remote-dir", default=os.environ.get("FENSY_REMOTE_DIR", DEFAULT_REMOTE_DIR))
    p.add_argument("--public-base-url", default=os.environ.get("FENSY_PUBLIC_BASE_URL", ""))
    return p.parse_args()


def main():
    args = parse_args()
    if not LOCAL_BIN.exists():
        raise FileNotFoundError(f"Missing Linux binary: {LOCAL_BIN}")

    host = args.host.strip()
    user = args.user.strip() or "root"
    password = args.password
    if not host and args.server_file:
        sf = Path(args.server_file)
        if not sf.exists():
            raise FileNotFoundError(f"Server file not found: {sf}")
        host, user, password = parse_server_file(sf)

    if not host or not password:
        print(
            "Error: provide --host and --password (or FENSY_DEPLOY_HOST / FENSY_DEPLOY_PASSWORD) "
            "or pass --server-file <path>.",
            file=sys.stderr,
        )
        sys.exit(2)

    remote_dir = args.remote_dir.rstrip("/")
    public_base = args.public_base_url.strip() or f"http://{host}:8090"

    print(f"Connecting to {user}@{host}...")
    ssh = paramiko.SSHClient()
    ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    ssh.connect(host, username=user, password=password, timeout=20)

    try:
        run_ssh(ssh, f"mkdir -p {remote_dir}/data")

        sftp = ssh.open_sftp()
        try:
            remote_bin_tmp = posixpath.join(remote_dir, "fensy-server-linux-amd64.new")
            print(f"Uploading {LOCAL_BIN.name} ({LOCAL_BIN.stat().st_size / (1024*1024):.2f} MB)...")
            sftp.put(str(LOCAL_BIN), remote_bin_tmp)
            sftp.put(str(LOCAL_DOCKERFILE), posixpath.join(remote_dir, "Dockerfile"))
            sftp.put(str(LOCAL_COMPOSE), posixpath.join(remote_dir, "docker-compose.yml"))
        finally:
            sftp.close()

        run_ssh(ssh, f"chmod +x {remote_dir}/fensy-server-linux-amd64.new && mv {remote_dir}/fensy-server-linux-amd64.new {remote_dir}/fensy-server-linux-amd64")

        # Initialize or update .env without rotating an existing admin password.
        _, stdout, _ = ssh.exec_command(f"cat {remote_dir}/.env 2>/dev/null || true", get_pty=False)
        env_out = stdout.read().decode("utf-8", errors="replace")
        stdout.channel.recv_exit_status()
        env_lines = [ln for ln in env_out.splitlines() if ln.strip()]
        env_map = {}
        for ln in env_lines:
            if "=" in ln and not ln.lstrip().startswith("#"):
                k, v = ln.split("=", 1)
                env_map[k.strip()] = v.strip()

        created_env = False
        if "FENSY_ADMIN_PASS" not in env_map:
            created_env = True
            env_map.setdefault("FENSY_ADMIN_USER", "admin")
            env_map["FENSY_ADMIN_PASS"] = secrets.token_urlsafe(18)
        env_map.setdefault("FENSY_QUIC_PUBLIC_ADDR", f"{host}:4244")
        env_map["FENSY_PUBLIC_BASE_URL"] = public_base

        rendered_env = "\n".join(f"{k}={v}" for k, v in env_map.items()) + "\n"
        sftp2 = ssh.open_sftp()
        try:
            with sftp2.file(posixpath.join(remote_dir, ".env"), "w") as fh:
                fh.write(rendered_env)
        finally:
            sftp2.close()
        run_ssh(ssh, f"chmod 600 {remote_dir}/.env")

        if created_env:
            print("=" * 60)
            print("INITIAL FENSY ADMIN CREDENTIALS GENERATED (stored in .env):")
            print(f"  Admin URL : {public_base}")
            print(f"  Username  : {env_map['FENSY_ADMIN_USER']}")
            print(f"  Password  : {env_map['FENSY_ADMIN_PASS']}")
            print("=" * 60)
        else:
            print(f"Preserved existing {remote_dir}/.env (updated FENSY_PUBLIC_BASE_URL).")

        # Open firewall ports if ufw is installed and active
        run_ssh(
            ssh,
            "if command -v ufw >/dev/null 2>&1 && ufw status | grep -q 'Status: active'; then "
            "ufw allow 8090/tcp >/dev/null && ufw allow 4244/udp >/dev/null && echo 'ufw updated'; "
            "else echo 'ufw not active/present'; fi",
            check=False,
        )

        # Build and start container
        code, _, _ = run_ssh(ssh, "docker compose version", check=False)
        compose_cmd = "docker compose" if code == 0 else "docker-compose"
        run_ssh(ssh, f"cd {remote_dir} && {compose_cmd} up -d --build")
        run_ssh(ssh, f"cd {remote_dir} && {compose_cmd} ps")
        run_ssh(ssh, f"sleep 2 && curl -sS http://127.0.0.1:8090/health && echo ''")
        run_ssh(ssh, "docker logs --tail 20 fensy-backend", check=False)
    finally:
        ssh.close()


if __name__ == "__main__":
    main()
