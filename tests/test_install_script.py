"""Self-contained checks for the Linux OpenBot host installer script."""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "install-openbot-host-linux.sh"


@unittest.skipIf(shutil.which("bash") is None, "bash is unavailable")
class InstallScriptTest(unittest.TestCase):
    def run_installer(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            text=True,
            capture_output=True,
            check=False,
            env=env,
        )

    def test_bash_syntax(self) -> None:
        proc = subprocess.run(
            ["bash", "-n", str(SCRIPT)],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_dry_run_vnc_prints_plan_without_secret(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            home = Path(tmp) / "home"
            home.mkdir()
            env = dict(os.environ)
            env["HOME"] = str(home)
            proc = self.run_installer(
                "--dry-run",
                "--name",
                "Test-Host",
                "--broker-auth",
                "secret123",
                "--vnc",
                "--repo",
                str(repo),
                env=env,
            )
            self.assertFalse((home / ".config").exists())
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        out = proc.stdout
        self.assertIn("openbot-Test-Host.env", out)
        self.assertIn("peers-openbot-bridge.service", out)
        self.assertIn("peers-x11vnc.service", out)
        self.assertIn("OpenBot.AppImage", out)
        self.assertIn("--appimage-extract", out)
        self.assertTrue("fuse-libs" in out or "libfuse2" in out, out)
        self.assertIn("x11vnc -storepasswd", out)
        self.assertNotIn("secret123", proc.stdout + proc.stderr)

    def test_dry_run_is_deterministic(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            home = Path(tmp) / "home"
            home.mkdir()
            env = dict(os.environ)
            env["HOME"] = str(home)
            args = (
                "--dry-run",
                "--name",
                "Test-Host",
                "--broker-auth",
                "secret123",
                "--vnc",
                "--repo",
                str(repo),
            )
            first = self.run_installer(*args, env=env)
            second = self.run_installer(*args, env=env)
        self.assertEqual(first.returncode, 0, first.stderr + first.stdout)
        self.assertEqual(second.returncode, 0, second.stderr + second.stdout)
        self.assertEqual(first.stdout, second.stdout)
        self.assertEqual(first.stderr, second.stderr)

    def write_executable(self, path: Path, content: str) -> None:
        path.write_text(content, encoding="utf-8")
        path.chmod(0o755)

    def test_no_packages_continues_and_uses_extracted_apprun_without_fuse2(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            fakebin = tmp / "bin"
            fakebin.mkdir()
            home = tmp / "home"
            home.mkdir()
            repo = tmp / "repo"
            repo.mkdir()
            (repo / "openbot_bridge.py").write_text("print('peers-ok')\n", encoding="utf-8")
            dest = tmp / "dest"

            self.write_executable(
                fakebin / "uname",
                "#!/bin/sh\nif [ \"$1\" = -s ]; then echo Linux; else echo arm64; fi\n",
            )
            self.write_executable(fakebin / "systemctl", "#!/bin/sh\nexit 0\n")
            self.write_executable(fakebin / "loginctl", "#!/bin/sh\nexit 0\n")
            self.write_executable(fakebin / "ldconfig", "#!/bin/sh\nexit 0\n")
            self.write_executable(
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
            proc = subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "--no-packages",
                    "--name",
                    "Test-Host",
                    "--broker-auth",
                    "secret123",
                    "--version",
                    "v0.81.2",
                    "--dest",
                    str(dest),
                    "--repo",
                    str(repo),
                ],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )

            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertNotIn("secret123", proc.stdout + proc.stderr)
            openbot_unit = (home / ".config/systemd/user/peers-openbot.service").read_text(encoding="utf-8")
            self.assertIn("squashfs-root/AppRun --no-sandbox", openbot_unit)
            self.assertNotIn("OpenBot.AppImage --no-sandbox", openbot_unit)
            self.assertIn("RestartSec=10", openbot_unit)
            self.assertIn("StartLimitBurst=5", openbot_unit)
            self.assertIn("StartLimitIntervalSec=120", openbot_unit)
            xvfb_unit = (home / ".config/systemd/user/peers-xvfb.service").read_text(encoding="utf-8")
            self.assertIn("RestartSec=5", xvfb_unit)
            bridge_unit = (home / ".config/systemd/user/peers-openbot-bridge.service").read_text(encoding="utf-8")
            self.assertIn("RestartSec=5", bridge_unit)
            self.assertIn(f"PEERS_BRIDGE_ENV_FILE={home}/.config/peers-bridge/openbot-Test-Host.env", bridge_unit)
            self.assertNotIn("~/.config", bridge_unit)
            env_file = home / ".config/peers-bridge/openbot-Test-Host.env"
            self.assertTrue(env_file.is_file())
            self.assertEqual(0o600, env_file.stat().st_mode & 0o777)
            self.assertNotIn("OPENBOT_AGENT=", env_file.read_text(encoding="utf-8"))

    def test_aborts_when_duplicate_openbot_service_active(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            home = root / "home"
            fakebin = root / "bin"
            repo = root / "repo"
            home.mkdir()
            fakebin.mkdir()
            repo.mkdir()
            (repo / "openbot_bridge.py").write_text("# stub\n", encoding="utf-8")

            self.write_executable(fakebin / "uname", "#!/bin/sh\n[ \"$1\" = \"-m\" ] && echo x86_64 || echo Linux\n")
            self.write_executable(
                fakebin / "systemctl",
                """#!/bin/sh
if [ "$1" = "--user" ] && [ "$2" = "show-environment" ]; then exit 0; fi
if [ "$1" = "is-active" ] && [ "$2" = "openbot.service" ]; then echo active; exit 0; fi
echo inactive
exit 3
""",
            )
            env = dict(os.environ)
            env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
            env["HOME"] = str(home)
            proc = subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "--no-packages",
                    "--name",
                    "DupHost",
                    "--repo",
                    str(repo),
                ],
                text=True,
                capture_output=True,
                check=False,
                env=env,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("openbot.service", proc.stderr)
            self.assertIn("crash-loop", proc.stderr)

    def test_no_bash4_only_constructs(self) -> None:
        text = SCRIPT.read_text(encoding="utf-8")
        for token in ("declare -A", "${,,", "mapfile", "readarray"):
            self.assertNotIn(token, text)


if __name__ == "__main__":
    unittest.main()
