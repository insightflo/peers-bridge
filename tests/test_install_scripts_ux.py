"""UX, safety, and portability tests for cross-platform installer scripts (#125-#134)."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INSTALL_SH = ROOT / "scripts" / "install.sh"
INSTALL_PS1 = ROOT / "scripts" / "install.ps1"
INSTALL_OPENBOT = ROOT / "scripts" / "install-openbot-host-linux.sh"


def _clean_env(tmp: Path) -> dict[str, str]:
    env = dict(os.environ)
    for key in (
        "PEERS_INSTALL_DIR",
        "PEERS_RELEASE_BASE_URL",
        "PEERS_HUB_URL",
        "PEERS_ENV_FILE",
        "PEERS_BRIDGE_ENV_FILE",
        "CLAUDE_PEERS_BROKER_URL",
        "CLAUDE_PEERS_BROKER_AUTH",
        "CLAUDE_PEERS_HUB_TOKEN",
    ):
        env.pop(key, None)
    home = tmp / "home"
    home.mkdir(parents=True, exist_ok=True)
    env["HOME"] = str(home)
    return env


def _write_exe(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)


def _write_fake_linux_arm64_uname(fakebin: Path) -> None:
    fakebin.mkdir(parents=True, exist_ok=True)
    _write_exe(
        fakebin / "uname",
        '#!/bin/sh\nif [ "$1" = "-s" ]; then echo Linux; else echo arm64; fi\n',
    )


class InstallShUxTests(unittest.TestCase):
    def test_shell_syntax_and_posix_purity(self) -> None:
        sh_check = subprocess.run(["sh", "-n", str(INSTALL_SH)], text=True, capture_output=True, check=False)
        self.assertEqual(sh_check.returncode, 0, sh_check.stderr)

        bash_check = subprocess.run(["bash", "-n", str(INSTALL_OPENBOT)], text=True, capture_output=True, check=False)
        self.assertEqual(bash_check.returncode, 0, bash_check.stderr)

        text = INSTALL_SH.read_text(encoding="utf-8")
        self.assertTrue(text.startswith("#!/bin/sh\n"))
        self.assertNotRegex(text, r"(?m)^\s*local\s+")
        self.assertNotRegex(text, r"(?:^|[\s;&|])\[\[\s")
        self.assertNotRegex(text, r"\s\]\](?:[\s;&|]|$)")
        self.assertNotRegex(text, r"\$\{[A-Za-z_][A-Za-z0-9_]*//")
        self.assertNotIn("declare ", text)
        self.assertNotIn("mapfile", text)

    def test_help_and_unknown_flag(self) -> None:
        for flag in ("--help", "-h"):
            with self.subTest(flag=flag):
                proc = subprocess.run(["sh", str(INSTALL_SH), flag], text=True, capture_output=True, check=False)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                for expected in ("--dry-run", "--install-dir", "--force", "--uninstall", "PEERS_INSTALL_DIR"):
                    self.assertIn(expected, proc.stdout)

        bad = subprocess.run(["sh", str(INSTALL_SH), "--not-a-real-flag"], text=True, capture_output=True, check=False)
        self.assertEqual(bad.returncode, 2, bad.stdout + bad.stderr)
        self.assertIn("--help", bad.stderr)

    def test_dry_run_prints_plan_and_next_steps_without_writing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            dest = tmp / "never-created-dir"
            env = _clean_env(tmp)
            proc = subprocess.run(
                ["sh", str(INSTALL_SH), "--dry-run", "--install-dir", str(dest)],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertFalse(dest.exists(), "dry-run must not create install dir or binary")
            for expected in (
                "Dry run:",
                "Detected platform:",
                f"Install destination: {dest}/peers",
                "Download source:",
                "Expected checksum source:",
                "Expected version source:",
                "Next steps:",
                "peers doctor --env-file ~/.peers-bridge/hub.env",
                "peers connect --cli auto --env-file ~/.peers-bridge/hub.env",
            ):
                self.assertIn(expected, proc.stdout)

    def test_uninstall_guards_dry_run_and_idempotency(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            env = _clean_env(tmp)

            # Refuse root /
            root_refusal = subprocess.run(
                ["sh", str(INSTALL_SH), "--uninstall", "--install-dir", "/"],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(root_refusal.returncode, 2, root_refusal.stdout + root_refusal.stderr)

            # Refuse empty --install-dir
            empty_flag = subprocess.run(
                ["sh", str(INSTALL_SH), "--uninstall", "--install-dir", ""],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(empty_flag.returncode, 2, empty_flag.stdout + empty_flag.stderr)

            # Refuse explicitly empty PEERS_INSTALL_DIR
            empty_env = dict(env)
            empty_env["PEERS_INSTALL_DIR"] = ""
            empty_env_res = subprocess.run(
                ["sh", str(INSTALL_SH), "--uninstall"],
                text=True,
                capture_output=True,
                check=False,
                env=empty_env,
            )
            self.assertEqual(empty_env_res.returncode, 2, empty_env_res.stdout + empty_env_res.stderr)

            # Dry-run uninstall preserves binary
            dest = tmp / "bin"
            dest.mkdir()
            dummy_peers = dest / "peers"
            sibling = dest / "keep-me"
            dummy_peers.write_text("#!/bin/sh\necho peers 1.0.0\n", encoding="utf-8")
            dummy_peers.chmod(0o755)
            sibling.write_text("do not delete\n", encoding="utf-8")

            dry_un = subprocess.run(
                ["sh", str(INSTALL_SH), "--uninstall", "--dry-run", "--install-dir", str(dest)],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(dry_un.returncode, 0, dry_un.stderr + dry_un.stdout)
            self.assertIn("Dry run: would remove", dry_un.stdout)
            self.assertTrue(dummy_peers.exists())

            # Actual uninstall removes only peers and keeps sibling
            real_un = subprocess.run(
                ["sh", str(INSTALL_SH), "--uninstall", "--install-dir", str(dest)],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(real_un.returncode, 0, real_un.stderr + real_un.stdout)
            self.assertIn("Removed", real_un.stdout)
            self.assertFalse(dummy_peers.exists())
            self.assertTrue(sibling.exists())

            # Idempotent second uninstall when absent
            second_un = subprocess.run(
                ["sh", str(INSTALL_SH), "--uninstall", "--install-dir", str(dest)],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(second_un.returncode, 0, second_un.stderr + second_un.stdout)
            self.assertIn("already absent", second_un.stdout)

    def test_hub_env_permission_audit_and_ls_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            env_file = tmp / "hub.env"
            env_file.write_text("CLAUDE_PEERS_BROKER_URL=http://127.0.0.1:7899\n", encoding="utf-8")

            # Loose 0644 -> warning with chmod 600
            env_file.chmod(0o644)
            env = _clean_env(tmp)
            env["PEERS_ENV_FILE"] = str(env_file)
            loose = subprocess.run(
                ["sh", str(INSTALL_SH), "--dry-run", "--install-dir", str(tmp / "out")],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(loose.returncode, 0, loose.stderr + loose.stdout)
            self.assertIn("WARNING:", loose.stderr)
            self.assertIn(f"chmod 600 {env_file}", loose.stderr)

            # Clean 0600 -> no warning
            env_file.chmod(0o600)
            clean = subprocess.run(
                ["sh", str(INSTALL_SH), "--dry-run", "--install-dir", str(tmp / "out")],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(clean.returncode, 0, clean.stderr + clean.stdout)
            self.assertNotIn("chmod 600", clean.stderr)

            # ls -ld fallback when stat fails
            fakebin = tmp / "fakebin"
            fakebin.mkdir()
            _write_exe(fakebin / "stat", "#!/bin/sh\nexit 1\n")
            env_file.chmod(0o644)
            env_fallback = dict(env)
            env_fallback["PATH"] = str(fakebin) + os.pathsep + env_fallback.get("PATH", "")
            fallback = subprocess.run(
                ["sh", str(INSTALL_SH), "--dry-run", "--install-dir", str(tmp / "out")],
                text=True,
                capture_output=True,
                check=False,
                env=env_fallback,
            )
            self.assertEqual(fallback.returncode, 0, fallback.stderr + fallback.stdout)
            self.assertIn(f"chmod 600 {env_file}", fallback.stderr)

    def test_already_up_to_date_short_circuit_force_and_no_skip_when_unknown(self) -> None:
        v1_body = b"#!/bin/sh\necho 'peers 1.2.3'\n"
        v1_sha = hashlib.sha256(v1_body).hexdigest()
        v2_body = b"#!/bin/sh\necho 'peers 2.0.0'\n"
        v2_sha = hashlib.sha256(v2_body).hexdigest()

        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            fakebin = tmp / "fakebin"
            _write_fake_linux_arm64_uname(fakebin)
            dest = tmp / "bin"
            dest.mkdir()
            target = dest / "peers"
            target.write_bytes(v1_body)
            target.chmod(0o755)

            download_hits: list[str] = []
            state = {"manifest_version": "1.2.3", "body": v1_body, "sha": v1_sha}

            class Handler(BaseHTTPRequestHandler):
                def do_GET(self) -> None:
                    download_hits.append(self.path)
                    if self.path == "/api/bundle/manifest":
                        payload = {
                            "version": state["manifest_version"],
                            "files": {"peers-linux-arm64": {"sha256": state["sha"]}},
                        }
                        body = json.dumps(payload).encode("utf-8")
                    elif self.path in ("/api/bundle/peers-linux-arm64", "/peers-linux-arm64"):
                        body = state["body"]
                    elif self.path == "/peers-checksums.txt":
                        body = f"{state['sha']}  peers-linux-arm64\n".encode("utf-8")
                    else:
                        self.send_error(404)
                        return
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def log_message(self, _fmt: str, *args: object) -> None:
                    return

            server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            base_url = f"http://127.0.0.1:{server.server_port}"
            try:
                env = _clean_env(tmp)
                env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
                env["CLAUDE_PEERS_BROKER_URL"] = base_url

                # 1. Matching version -> short-circuits without downloading binary
                skip_proc = subprocess.run(
                    ["sh", str(INSTALL_SH), "--install-dir", str(dest)],
                    text=True,
                    capture_output=True,
                    check=False,
                    env=env,
                )
                self.assertEqual(skip_proc.returncode, 0, skip_proc.stderr + skip_proc.stdout)
                self.assertIn("already up to date", skip_proc.stdout)
                self.assertNotIn("/api/bundle/peers-linux-arm64", download_hits)

                # 2. --force bypasses short-circuit and downloads
                download_hits.clear()
                force_proc = subprocess.run(
                    ["sh", str(INSTALL_SH), "--force", "--install-dir", str(dest)],
                    text=True,
                    capture_output=True,
                    check=False,
                    env=env,
                )
                self.assertEqual(force_proc.returncode, 0, force_proc.stderr + force_proc.stdout)
                self.assertIn("/api/bundle/peers-linux-arm64", download_hits)
                self.assertIn("Version verified against hub manifest: 1.2.3", force_proc.stdout)

                # 2b. Manifest version mismatch prints clear warning after install
                download_hits.clear()
                state["manifest_version"] = "9.9.9"
                mismatch_proc = subprocess.run(
                    ["sh", str(INSTALL_SH), "--install-dir", str(dest)],
                    text=True,
                    capture_output=True,
                    check=False,
                    env=env,
                )
                self.assertEqual(mismatch_proc.returncode, 0, mismatch_proc.stderr + mismatch_proc.stdout)
                self.assertIn("WARNING: installed version", mismatch_proc.stderr)
                self.assertIn("9.9.9", mismatch_proc.stderr)

                # 3. Unknown target version (release URL without tag) NEVER skips download
                download_hits.clear()
                state["body"] = v2_body
                state["sha"] = v2_sha
                rel_env = _clean_env(tmp)
                rel_env["PATH"] = str(fakebin) + os.pathsep + rel_env.get("PATH", "")
                rel_env["PEERS_RELEASE_BASE_URL"] = base_url
                rel_proc = subprocess.run(
                    ["sh", str(INSTALL_SH), "--install-dir", str(dest)],
                    text=True,
                    capture_output=True,
                    check=False,
                    env=rel_env,
                )
                self.assertEqual(rel_proc.returncode, 0, rel_proc.stderr + rel_proc.stdout)
                self.assertIn("/peers-linux-arm64", download_hits)
                self.assertEqual(target.read_bytes(), v2_body)
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=2)

    def test_wget_fallback_works_when_curl_absent(self) -> None:
        text = INSTALL_SH.read_text(encoding="utf-8")
        self.assertIn("downloader=wget", text)
        self.assertNotIn("need_cmd curl", text)

        body = b"#!/bin/sh\necho 'peers 3.1.4'\n"
        sha = hashlib.sha256(body).hexdigest()

        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            # Build an isolated PATH directory containing standard tools + fake wget, WITHOUT curl
            iso_bin = tmp / "iso_bin"
            iso_bin.mkdir()
            _write_fake_linux_arm64_uname(iso_bin)
            for tool in ("awk", "sed", "tr", "mktemp", "cp", "chmod", "mv", "rm", "mkdir", "ls", "stat", "shasum", "sha256sum"):
                found = shutil.which(tool)
                if found:
                    (iso_bin / tool).symlink_to(found)

            # Fake wget implemented via python3 stdlib so no network or real wget is required
            python_exe = shutil.which("python3") or "python3"
            _write_exe(
                iso_bin / "wget",
                f"""#!{python_exe}
import sys, urllib.request
args = sys.argv[1:]
out = None
url = None
i = 0
while i < len(args):
    if args[i] == "-O" and i + 1 < len(args):
        out = args[i + 1]
        i += 2
    elif args[i].startswith("--config="):
        i += 1
    elif args[i].startswith("-"):
        i += 1
    else:
        url = args[i]
        i += 1
with urllib.request.urlopen(url, timeout=5) as resp:
    data = resp.read()
with open(out, "wb") as f:
    f.write(data)
""",
            )

            class Handler(BaseHTTPRequestHandler):
                def do_GET(self) -> None:
                    if self.path == "/peers-linux-arm64":
                        payload = body
                    elif self.path == "/peers-checksums.txt":
                        payload = f"{sha}  peers-linux-arm64\n".encode("utf-8")
                    else:
                        self.send_error(404)
                        return
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)

                def log_message(self, _fmt: str, *args: object) -> None:
                    return

            server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                env = _clean_env(tmp)
                env["PATH"] = str(iso_bin)
                env["PEERS_RELEASE_BASE_URL"] = f"http://127.0.0.1:{server.server_port}"
                dest = tmp / "installed"
                proc = subprocess.run(
                    ["/bin/sh", str(INSTALL_SH), "--install-dir", str(dest)],
                    text=True,
                    capture_output=True,
                    check=False,
                    env=env,
                )
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=2)

            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertEqual((dest / "peers").read_bytes(), body)


class InstallPs1StaticTests(unittest.TestCase):
    def test_parameters_dry_run_uninstall_version_check_and_arm64_guidance(self) -> None:
        text = INSTALL_PS1.read_text(encoding="utf-8-sig")
        for required in (
            "[switch]$Help",
            "[string]$InstallDir",
            "[switch]$DryRun",
            "[switch]$Force",
            "[switch]$Uninstall",
            "Show-Usage",
            "Test-IsUnsafeUninstallDir",
            "already up to date",
            "Test-VersionsMatch",
            "Version verified against",
            "peers doctor",
            "peers connect --cli auto",
            "restart your terminal",
            "ARM64",
            "PEERS_ALLOW_AMD64_EMULATION",
            "go install github.com/insightflo/peers-bridge/cmd/peers@latest",
        ):
            self.assertIn(required, text)
        # Ensure param() block appears before executable statements
        self.assertRegex(text, r"\A\s*\[CmdletBinding\(\)\]\s*\nparam\(")


@unittest.skipIf(shutil.which("bash") is None, "bash is unavailable")
class InstallOpenbotHostLinuxUxTests(unittest.TestCase):
    def test_help_documents_uninstall_and_strict(self) -> None:
        proc = subprocess.run(["bash", str(INSTALL_OPENBOT), "--help"], text=True, capture_output=True, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("--uninstall", proc.stdout)
        self.assertIn("--strict", proc.stdout)

    def test_uninstall_dry_run_and_actual_only_removes_managed_units(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            home = tmp / "home"
            unit_dir = home / ".config/systemd/user"
            unit_dir.mkdir(parents=True)

            managed = (
                "peers-openbot-bridge.service",
                "peers-openbot.service",
                "peers-xvfb.service",
                "peers-x11vnc.service",
            )
            for name in managed:
                (unit_dir / name).write_text("[Unit]\nDescription=test\n", encoding="utf-8")
            unrelated = unit_dir / "openbot.service"
            unrelated.write_text("[Unit]\nDescription=keep\n", encoding="utf-8")

            env = dict(os.environ)
            env["HOME"] = str(home)

            # Dry-run uninstall touches nothing
            dry = subprocess.run(
                ["bash", str(INSTALL_OPENBOT), "--uninstall", "--dry-run"],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(dry.returncode, 0, dry.stderr + dry.stdout)
            for name in managed:
                self.assertIn(name, dry.stdout)
                self.assertTrue((unit_dir / name).exists())

            # Actual uninstall with fake Linux uname + systemctl
            fakebin = tmp / "bin"
            _write_fake_linux_arm64_uname(fakebin)
            ctl_log = tmp / "systemctl.log"
            _write_exe(
                fakebin / "systemctl",
                f'#!/bin/sh\necho "$*" >> "{ctl_log}"\nexit 0\n',
            )
            env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
            real = subprocess.run(
                ["bash", str(INSTALL_OPENBOT), "--uninstall"],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(real.returncode, 0, real.stderr + real.stdout)
            for name in managed:
                self.assertFalse((unit_dir / name).exists(), f"{name} should be removed")
            self.assertTrue(unrelated.exists(), "unrelated openbot.service must remain untouched")
            log_text = ctl_log.read_text(encoding="utf-8")
            self.assertIn("--user daemon-reload", log_text)
            for name in managed:
                self.assertIn(f"--user disable --now {name}", log_text)

            # Idempotent second run
            again = subprocess.run(
                ["bash", str(INSTALL_OPENBOT), "--uninstall"],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertEqual(again.returncode, 0, again.stderr + again.stdout)
            self.assertIn("no managed OpenBot host unit files were present", again.stdout)

    def test_vnc_missing_passwd_warns_by_default_and_fails_only_with_strict(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            fakebin = tmp / "bin"
            home = tmp / "home"
            repo = tmp / "repo"
            dest = tmp / "dest"
            fakebin.mkdir()
            home.mkdir()
            repo.mkdir()
            (repo / "openbot_bridge.py").write_text("print('ok')\n", encoding="utf-8")

            _write_fake_linux_arm64_uname(fakebin)
            _write_exe(fakebin / "systemctl", "#!/bin/sh\nexit 0\n")
            _write_exe(fakebin / "loginctl", "#!/bin/sh\nexit 0\n")
            _write_exe(fakebin / "ldconfig", "#!/bin/sh\nexit 0\n")
            _write_exe(
                fakebin / "curl",
                """#!/bin/sh
out=''
prev=''
for arg in "$@"; do
    if [ "$prev" = '-o' ]; then out=$arg; fi
    prev=$arg
done
if [ -n "$out" ]; then
    cat > "$out" <<'APP'
#!/bin/sh
if [ "$1" = '--appimage-extract' ]; then
    mkdir -p squashfs-root/resources/cli
    touch squashfs-root/resources/cli/openbot-cli.mjs
    printf '#!/bin/sh\\n' > squashfs-root/AppRun
    chmod +x squashfs-root/AppRun
fi
APP
    chmod +x "$out"
    exit 0
fi
cat <<'JSON'
{"tag_name":"v0.81.2","assets":[{"name":"OpenBot-0.81.2-arm64.AppImage","browser_download_url":"https://example.invalid/OpenBot-0.81.2-arm64.AppImage"}]}
JSON
""",
            )

            env = dict(os.environ)
            env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
            env["HOME"] = str(home)
            common_args = [
                "bash",
                str(INSTALL_OPENBOT),
                "--no-packages",
                "--vnc",
                "--name",
                "VncHost",
                "--version",
                "v0.81.2",
                "--dest",
                str(dest),
                "--repo",
                str(repo),
            ]

            # Default (without --strict): warns about missing vnc.passwd and exits 0
            default_run = subprocess.run(common_args, text=True, capture_output=True, check=False, env=env)
            self.assertEqual(default_run.returncode, 0, default_run.stderr + default_run.stdout)
            self.assertIn("VNC password file is missing", default_run.stderr)

            # With --strict: warns and exits 1
            strict_run = subprocess.run([*common_args, "--strict"], text=True, capture_output=True, check=False, env=env)
            self.assertEqual(strict_run.returncode, 1, strict_run.stderr + strict_run.stdout)
            self.assertIn("VNC password file is missing", strict_run.stderr)
            self.assertIn("--strict", strict_run.stderr)


if __name__ == "__main__":
    unittest.main()
