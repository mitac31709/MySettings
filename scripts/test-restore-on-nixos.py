#!/usr/bin/env python3
"""Exercise restore-on-nixos.sh with a real, disposable local backup.

Requires restic, rclone, and jq on PATH. No Google or Bitwarden access is used.
"""

import json
import os
from pathlib import Path
import pty
import select
import shutil
import sqlite3
import stat
import subprocess
import tempfile
import time
import unittest


SCRIPT = Path(__file__).resolve().with_name("restore-on-nixos.sh")
SUCCESS = "復元と検証が完了しました。"


def write_sudo_shim(shim_dir: Path, *, allow_service_reloads: bool = False) -> Path:
    """Create a sudo test shim that logs calls and blocks accidental host reloads."""
    sudo_shim = shim_dir / "sudo"
    if allow_service_reloads:
        sudo_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'printf "%s\\n" "$*" >> "$SUDO_LOG"\n'
            'case ${1:-} in\n'
            '  mkdir|chmod|cp|chown|find|systemctl|nmcli)\n'
            '    exit 0\n'
            '    ;;\n'
            '  *)\n'
            '    printf "unexpected command via sudo shim: %s\\n" "$*" >&2\n'
            '    exit 97\n'
            '    ;;\n'
            'esac\n',
            encoding="utf-8",
        )
    else:
        sudo_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'printf "%s\\n" "$*" >> "$SUDO_LOG"\n'
            'case ${1:-} in\n'
            '  chown)\n'
            '    exit 0\n'
            '    ;;\n'
            '  mkdir|chmod|cp|find)\n'
            '    exec "$@"\n'
            '    ;;\n'
            '  *)\n'
            '    printf "unexpected live host command via sudo shim: %s\\n" "$*" >&2\n'
            '    exit 97\n'
            '    ;;\n'
            'esac\n',
            encoding="utf-8",
        )
    sudo_shim.chmod(0o700)
    return sudo_shim


def run_in_pty(command, *, cwd, env, steps, timeout=15):
    """Drive an interactive bash invocation through a real PTY."""
    master, slave = pty.openpty()
    proc = subprocess.Popen(
        command,
        cwd=cwd,
        env=env,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        close_fds=True,
    )
    os.close(slave)
    output = bytearray()
    scan_pos = 0
    step_index = 0
    deadline = time.monotonic() + timeout
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                proc.kill()
                raise TimeoutError(
                    f"Timed out waiting at step {step_index}/{len(steps)}.\n"
                    f"Captured output:\n{output.decode(errors='replace')}"
                )
            ready, _, _ = select.select([master], [], [], min(0.2, remaining))
            if ready:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    chunk = b""
                if chunk:
                    output.extend(chunk)
                elif proc.poll() is not None:
                    break
            elif proc.poll() is not None:
                # Drain any buffered bytes already emitted before exit.
                while True:
                    more, _, _ = select.select([master], [], [], 0.05)
                    if not more:
                        break
                    try:
                        chunk = os.read(master, 4096)
                    except OSError:
                        break
                    if not chunk:
                        break
                    output.extend(chunk)
                break

            while step_index < len(steps):
                expect, send = steps[step_index]
                needle = expect.encode()
                idx = output.find(needle, scan_pos)
                if idx != -1:
                    scan_pos = idx + len(needle)
                    os.write(master, (send + "\n").encode())
                    step_index += 1
                    time.sleep(0.02)
                else:
                    break
        rc = proc.wait(timeout=5)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        os.close(master)
    return rc, output.decode(errors="replace"), step_index


class RestoreIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for tool in ("restic", "rclone", "jq"):
            if not shutil.which(tool):
                raise RuntimeError(f"Required test dependency is missing: {tool}")
        cls.restic = shutil.which("restic")
        cls.temporary = tempfile.TemporaryDirectory(prefix="restore-integration-")
        cls.addClassCleanup(cls.temporary.cleanup)
        cls.root = Path(cls.temporary.name)
        cls.repository = cls.root / "restic" / "mitac-home"
        cls.repository.parent.mkdir()
        cls.home = cls.root / "isolated-user"
        cls.home.mkdir()
        cls.config = cls.root / "rclone.conf"
        cls.config.write_text("[gdrive]\ntype = local\n", encoding="utf-8")
        cls.config.chmod(0o600)
        cls.environment = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith(("RESTIC_", "RCLONE_", "RBW_", "RESTORE_"))
            or key == "RESTORE_HELPER_BIN"
        }
        cls.environment.update(
            HOME=str(cls.home),
            XDG_CACHE_HOME=str(cls.root / "cache"),
            RCLONE_CONFIG=str(cls.config),
            RESTIC_CACHE_DIR=str(cls.root / "restic-cache"),
            RESTIC_PASSWORD="disposable-local-fixture-password",
            RESTORE_NO_RBW="1",
            RESTORE_HOST="mitac",
            TZ="UTC",
        )
        cls.run_restic("init")

        old_source = cls.root / "old-home"
        old_source.mkdir()
        (old_source / "old-only.txt").write_text("old snapshot\n", encoding="utf-8")
        cls.old_id = cls.backup(
            "old-home", host="old-machine", time="2026-01-01 01:00:00"
        )

        cls.expected_files = {
            "home/mitac/.local/share/fonts/hiragino-otf/test-font.otf": b"font fixture\x00\xff",
            "home/mitac/Documents/notes.txt": "復元するメモ\n".encode(),
            "home/mitac/.config/example.conf": b"setting = restored\n",
            "run/restic-backups-home/system/bluetooth/AA:BB": b"system fixture\n",
        }
        for name, contents in cls.expected_files.items():
            destination = cls.root / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(contents)
        cls.latest_id = cls.backup(
            "home/mitac",
            "run/restic-backups-home/system",
            host="new-machine",
            time="2026-01-02 01:00:00",
        )

    @classmethod
    def run_restic(cls, *arguments):
        result = subprocess.run(
            [cls.restic, "--repo", str(cls.repository), *arguments],
            cwd=cls.root,
            env=cls.environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
        )
        if result.returncode:
            raise RuntimeError(
                f"Fixture restic command failed: {arguments}\n"
                f"{result.stdout}\n{result.stderr}"
            )
        return result.stdout

    @classmethod
    def backup(cls, *paths, host, time):
        output = cls.run_restic(
            "backup", "--json", "--host", host, "--time", time, *paths
        )
        summaries = [json.loads(line) for line in output.splitlines()]
        return next(item["snapshot_id"] for item in summaries if "snapshot_id" in item)

    def setUp(self):
        self.case_directory = Path(tempfile.mkdtemp(dir=self.root, prefix="case-"))
        self.target = self.case_directory / "restored"

    def restore(self, *args, environment=None, include_default_target=True):
        cmd_args = list(args)
        if include_default_target:
            cmd_args.append(str(self.target))
        # The real script runs unchanged; only its machine/user prerequisite is
        # replaced so the local transport can be exercised on the test host.
        return subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "restore-integration",
                str(SCRIPT),
                *cmd_args,
            ],
            cwd=self.root,
            env=environment or self.environment,
            stdin=subprocess.DEVNULL,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
        )

    def test_latest_snapshot_restores_all_bytes(self):
        result = self.restore()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        self.assertEqual(
            (self.target / ".restored-snapshot-id").read_text().strip(),
            self.latest_id,
        )
        for name, contents in self.expected_files.items():
            with self.subTest(file=name):
                self.assertEqual((self.target / name).read_bytes(), contents)
        self.assertFalse((self.target / "old-home").exists())

    def test_existing_target_is_unchanged(self):
        self.target.mkdir()
        sentinel = self.target / "keep.txt"
        sentinel.write_bytes(b"existing user file\n")
        result = self.restore()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(sentinel.read_bytes(), b"existing user file\n")
        self.assertEqual(list(self.target.iterdir()), [sentinel])
        self.assertNotIn(SUCCESS, result.stdout)

    def test_wrong_password_does_not_create_target(self):
        environment = dict(self.environment, RESTIC_PASSWORD="incorrect-fixture-password")
        result = self.restore(environment=environment)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.target.exists())
        self.assertNotIn(SUCCESS, result.stdout)

    def test_non_tty_without_password_fails(self):
        environment = {
            key: value
            for key, value in self.environment.items()
            if key != "RESTIC_PASSWORD"
        }
        result = self.restore(environment=environment)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("RESTIC_PASSWORD", result.stderr)
        self.assertFalse(self.target.exists())
        self.assertNotIn(SUCCESS, result.stdout)

    def test_pty_password_prompt_retries_then_restores(self):
        environment = {
            key: value
            for key, value in self.environment.items()
            if key != "RESTIC_PASSWORD"
        }
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "restore-pty-integration",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=environment,
            steps=[
                ("restic 暗号化パスワードを入力してください", ""),
                ("パスワードは空にできません。", "wrong-password"),
                ("パスワードを再入力しますか？ [Y/n]", "y"),
                ("入力は非表示）:", "disposable-local-fixture-password"),
            ],
            timeout=60,
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertEqual(
            (self.target / ".restored-snapshot-id").read_text().strip(),
            self.latest_id,
        )

    def test_default_in_place_restores_all_locations(self):
        restore_root = self.case_directory / "root"
        stage_parent = self.case_directory / "var-tmp"
        existing_home = restore_root / "home" / "mitac" / "MySettings"
        existing_home.mkdir(parents=True)
        (restore_root / "home" / "mitac" / "Documents").mkdir(parents=True)
        stale_file = existing_home / "README.md"
        stale_file.write_text("old checkout", encoding="utf-8")
        stage_parent.mkdir()

        sudo_log = self.case_directory / "sudo.log"
        shim_bin = self.case_directory / "bin"
        shim_bin.mkdir()
        write_sudo_shim(shim_bin)

        env = dict(
            self.environment,
            HOME=str(restore_root / "home" / "mitac"),
            PATH=f"{shim_bin}:{self.environment['PATH']}",
            RESTORE_ROOT=str(restore_root),
            RESTORE_STAGE_PARENT=str(stage_parent),
            SUDO_LOG=str(sudo_log),
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "restore-integration-inplace",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        for name, contents in self.expected_files.items():
            if name.startswith("home/mitac/"):
                self.assertEqual((restore_root / name).read_bytes(), contents)
        bt_file = restore_root / "var/lib/bluetooth/AA:BB"
        self.assertEqual(bt_file.read_bytes(), b"system fixture\n")
        self.assertEqual(list(stage_parent.iterdir()), [])
        sudo_calls = sudo_log.read_text(encoding="utf-8")
        self.assertIn(f"chown -R root:root -- {restore_root}/var/lib/bluetooth", sudo_calls)
        self.assertNotIn("NetworkManager", sudo_calls)
        self.assertNotIn("systemctl", sudo_calls)
        self.assertNotIn("nmcli", sudo_calls)

    def test_restore_failure_preserves_exit_status(self):
        # Keep real repository discovery/stats, but force an interrupted restore.
        # A successful marker must never be written after the restore fails.
        shim_directory = self.case_directory / "bin"
        shim_directory.mkdir()
        shim = shim_directory / "restic"
        shim.write_text(
            '#!/usr/bin/env bash\n'
            'if [[ ${1:-} == restore ]]; then\n'
            '  printf "fixture: restore interrupted\\n" >&2\n'
            '  exit 23\n'
            'fi\n'
            'exec "$FIXTURE_RESTIC" "$@"\n',
            encoding="utf-8",
        )
        shim.chmod(0o700)
        environment = dict(
            self.environment,
            PATH=f"{shim_directory}:{self.environment['PATH']}",
            FIXTURE_RESTIC=self.restic,
        )
        result = self.restore(environment=environment)
        self.assertEqual(result.returncode, 23, result.stdout + result.stderr)
        self.assertTrue(self.target.is_dir())
        self.assertFalse((self.target / ".restored-snapshot-id").exists())
        self.assertNotIn(SUCCESS, result.stdout)

    def _build_multi_device_snapshot(self, repo_name="vaio-home"):
        repo_path = self.root / "restic" / repo_name
        fixture_root = self.case_directory / "multi-src"
        fixture_root.mkdir(parents=True, exist_ok=True)
        src_home = fixture_root / "home" / "mitac"
        src_sys = fixture_root / "run" / "restic-backups-home" / "system"

        def write_bytes(rel_path, content, mode=0o600):
            p = fixture_root / rel_path
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(content)
            p.chmod(mode)
            return p

        def write_text(rel_path, text, mode=0o600):
            return write_bytes(rel_path, text.encode("utf-8"), mode=mode)

        # System state: Tailscale, WARP, Bluetooth (must drop on --new-device), NM (sanitize interface/mac)
        write_text("run/restic-backups-home/system/tailscale/tailscaled.state", "vaio-nodekey")
        write_text("run/restic-backups-home/system/cloudflare-warp/reg.json", '{"reg":"vaio"}')
        write_text("run/restic-backups-home/system/bluetooth/AA:BB:CC:DD/info", "bt-key")
        write_text(
            "run/restic-backups-home/system/nm-connections/corp.nmconnection",
            "[connection]\nid=corp\nuuid=1111\ntype=wifi\ninterface-name=wlp1s0\n\n"
            "[wifi]\nmode=infrastructure\nssid=CorpWiFi\nmac-address=AA:BB:CC:DD:EE:FF\n\n"
            "[wifi-security]\nkey-mgmt=wpa-psk\npsk=super-secret-psk\n",
            mode=0o600,
        )

        # Portable / personal data (must keep)
        write_text("home/mitac/Documents/notes.txt", "vaio-note\n", mode=0o644)
        write_text("home/mitac/.ssh/id_ed25519", "SSH-KEY\n", mode=0o600)
        write_text("home/mitac/.config/gh/hosts.yml", "github.com:\n  oauth_token: keep\n")
        write_text("home/mitac/.local/share/keyrings/login.keyring", "keyring-bytes")
        write_text("home/mitac/MySettings/hosts/chromebook/hardware-configuration.nix", "# old-snapshot-hw\n", mode=0o644)

        # rbw snapshot state (must drop device_id/cache)
        write_text("home/mitac/.local/share/rbw/device_id", "vaio-device-uuid")
        write_text("home/mitac/.cache/rbw/vault.json", "{}")
        write_text("home/mitac/.config/rbw/config.json", '{"email":"old@example.com"}')

        # P2P / KVM / Remote
        write_text("home/mitac/.local/share/app.uniclipboard.desktop/peer.json", "{}")
        write_text("home/mitac/.local/state/app.uniclipboard.desktop/state", "{}")
        write_text("home/mitac/.config/lan-mouse/lan-mouse.pem", "VAIO-TLS-KEY")
        write_text("home/mitac/.config/lan-mouse/config.toml", "port = 4242\n", mode=0o644)
        write_text("home/mitac/.local/share/org.localsend.localsend_app/shared_preferences.json", '{"ls_alias":"vaio"}')
        write_text("home/mitac/.local/share/dev.mandre.rquickshare/.settings.json", '{"visibility":1}', mode=0o644)
        write_text("home/mitac/.local/share/dev.mandre.rquickshare/storage/salt", "12345678")
        write_text("home/mitac/.local/share/dev.mandre.rquickshare/mediakeys/v1/salt", "abcdefgh")
        write_text("home/mitac/.parsec-persistent", "old-id")
        write_text("home/mitac/.parsec/user.bin", "parsec-token")
        write_text("home/mitac/.parsec/appdata.json", '{"peer":"vaio"}')
        write_text("home/mitac/.parsec/config.json", '{"decoder_h265":true}', mode=0o644)

        # Vivaldi
        write_text(
            "home/mitac/.config/vivaldi/Local State",
            json.dumps({
                "user_experience_metrics": {"client_id": "vaio-metrics"},
                "signin": {"allowed": True},
                "vivaldi": {"unique_user_id": "vaio-viv-id", "stats": {"foo": 1}, "translate": {}},
                "profile": {"info_cache": {"Default": {"name": "mitac"}}},
            }),
        )
        write_text(
            "home/mitac/.config/vivaldi/Default/Preferences",
            json.dumps({
                "sync": {"gaia_id": "12345"},
                "invalidation": {"per_sender_registered_for_invalidation": {}},
                "gcm": {"push_messaging_application_id_map": {}},
                "gaia_cookie": {"hash": "abc"},
                "vivaldi": {"vivaldi_account": {"username": "mitac"}, "tabs": {"vertical": True}},
                "browser": {"theme": {"color_scheme": 2}},
            }),
        )
        write_text("home/mitac/.config/vivaldi/Default/Bookmarks", '{"roots":{}}')
        write_text("home/mitac/.config/vivaldi/Default/Notes", '{"children":[]}')
        write_text("home/mitac/.config/vivaldi/Default/Cookies", "cookie-db")
        write_text("home/mitac/.config/vivaldi/Default/Login Data", "login-db")
        write_text("home/mitac/.config/vivaldi/Default/GCM Store/key", "gcm-key")
        write_text("home/mitac/.config/vivaldi/Default/Sync Data/LevelDB/LOCK", "")
        write_text("home/mitac/.config/vivaldi/Default/trusted_vault.pb", "vault")
        write_text("home/mitac/.config/vivaldi/Default/AccountBookmarks", "acct")
        write_text("home/mitac/.config/vivaldi/Default/Sessions/Session_1", "tab")

        # Cursor (JSON + real SQLite DB + SingletonLock symlink)
        write_text("home/mitac/.config/Cursor/machineid", "vaio-machine-id")
        write_text("home/mitac/.config/Cursor/Cookies", "cursor-cookies")
        write_text("home/mitac/.config/Cursor/Local Storage/leveldb/CURRENT", "1")
        write_text("home/mitac/.config/Cursor/User/settings.json", '{"editor.fontSize":14}', mode=0o644)
        write_text("home/mitac/.config/Cursor/User/globalStorage/anysphere.cursor-agent-host/host.key", "secret")
        write_text("home/mitac/.config/Cursor/User/globalStorage/mcp-oauth-attempts/1.json", "{}")
        write_text(
            "home/mitac/.config/Cursor/User/globalStorage/storage.json",
            json.dumps({
                "telemetry.machineId": "vaio-m",
                "telemetry.macMachineId": "vaio-mm",
                "telemetry.devDeviceId": "vaio-dd",
                "telemetry.sqmId": "vaio-sqm",
                "theme": "Default Dark+",
            }),
        )
        db_path = src_home / ".config" / "Cursor" / "User" / "globalStorage" / "state.vscdb"
        con = sqlite3.connect(str(db_path))
        con.execute("CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)")
        con.executemany(
            "INSERT INTO ItemTable VALUES (?, ?)",
            [
                ("cursorAuth/accessToken", "tok-access"),
                ("cursorAuth/refreshToken", "tok-refresh"),
                ("secret://cursorAuth/openAIKey", "enc-secret"),
                ("mcpOAuth.global.abc", "mcp-tok"),
                ("remoteAgentHost.targetId", "vaio-target"),
                ("adminSettings.cachedAuthId", "user-1"),
                ("glass.lastSignedInAuthId", "user-1"),
                ("anysphere.remote-ssh", '{"kept":true}'),
                ("workbench.colorTheme", "Keep Me"),
            ],
        )
        con.commit()
        con.close()
        (src_home / ".config" / "Cursor" / "SingletonLock").symlink_to("vaio-1234")

        # Codex / ChatGPT / Grok Bot / Discord / Steam / CLIs / Firefox
        write_text("home/mitac/.codex/auth.json", '{"token":"vaio"}')
        write_text("home/mitac/.codex/installation_id", "codex-uuid")
        write_text("home/mitac/.codex/state_5.sqlite", "db")
        write_text("home/mitac/.codex/..codex-global-state.json.tmp-1", "{}")
        write_text("home/mitac/.codex/config.toml", 'model = "gpt-5"\n', mode=0o644)
        write_text("home/mitac/.codex/skills/custom/SKILL.md", "# skill\n", mode=0o644)
        write_text("home/mitac/.config/Codex/.codex-tpp-local-executor-installation-id", "exec-id")
        write_text("home/mitac/.config/Codex/Cookies", "c")
        write_text("home/mitac/.config/Codex/Default/Cookies", "c2")
        write_text("home/mitac/.config/Grok Bot/sand-secrets.json", '{"s":"x"}')
        write_text("home/mitac/.config/Grok Bot/sand-client-persistence/state", "1")
        write_text("home/mitac/.config/Grok Bot/Cookies", "gc")
        write_text("home/mitac/.config/discord/settings.json", '{"SKIP_HOST_UPDATE":true}', mode=0o644)
        write_text("home/mitac/.config/discord/Cookies", "dc")
        write_text("home/mitac/.config/discord/Local Storage/leveldb/LOG", "tok")
        write_text("home/mitac/.local/share/Steam/ssfn123456", "guard")
        write_text("home/mitac/.local/share/Steam/config/loginusers.vdf", '"users" { "1" {} }')
        write_text("home/mitac/.local/share/Steam/config/libraryfolders.vdf", '"libraryfolders" {}', mode=0o644)
        write_text(
            "home/mitac/.local/share/Steam/config/config.vdf",
            '"InstallConfigStore"\n'
            '{\n'
            '\t"Software"\n'
            '\t{\n'
            '\t\t"Valve"\n'
            '\t\t{\n'
            '\t\t\t"Steam"\n'
            '\t\t\t{\n'
            '\t\t\t\t"ShaderCacheManager"\n'
            '\t\t\t\t{\n'
            '\t\t\t\t\t"Keep"\t\t"1"\n'
            '\t\t\t\t}\n'
            '\t\t\t\t"Accounts"\n'
            '\t\t\t\t{\n'
            '\t\t\t\t\t"mitac"\n'
            '\t\t\t\t\t{\n'
            '\t\t\t\t\t\t"SteamID"\t\t"76561198000000000"\n'
            '\t\t\t\t\t}\n'
            '\t\t\t\t}\n'
            '\t\t\t\t"ConnectCache"\n'
            '\t\t\t\t{\n'
            '\t\t\t\t\t"tok"\t\t"secret"\n'
            '\t\t\t\t}\n'
            '\t\t\t\t"depots"\n'
            '\t\t\t\t{\n'
            '\t\t\t\t\t"4183111"\t\t"kept"\n'
            '\t\t\t\t}\n'
            '\t\t\t}\n'
            '\t\t}\n'
            '\t}\n'
            '}\n',
        )
        write_text("home/mitac/.gemini/antigravity-cli/installation_id", "agy-uuid")
        write_text("home/mitac/.gemini/antigravity-cli/settings.json", '{"keep":true}')
        write_text("home/mitac/.local/share/opencode/auth.json", '{"k":"v"}')
        write_text("home/mitac/.local/share/opencode/opencode.db", "db")
        write_text("home/mitac/.mozilla/firefox/abc.default-release/signedInUser.json", '{"email":"a"}')
        write_text("home/mitac/.mozilla/firefox/abc.default-release/cookies.sqlite", "c")
        write_text("home/mitac/.mozilla/firefox/abc.default-release/places.sqlite", "bookmarks")

        if not repo_path.exists():
            subprocess.run(
                [self.restic, "--repo", str(repo_path), "init"],
                cwd=fixture_root,
                env=self.environment,
                check=True,
                capture_output=True,
                timeout=30,
            )
        subprocess.run(
            [
                self.restic,
                "--repo",
                str(repo_path),
                "backup",
                "--host",
                repo_name.removesuffix("-home"),
                "home/mitac",
                "run/restic-backups-home/system",
            ],
            cwd=fixture_root,
            env=self.environment,
            check=True,
            capture_output=True,
            timeout=60,
        )
        return repo_path

    def test_repo_resolution_flags_and_hostname_fallback(self):
        # Argument validation errors
        bad_cases = [
            ("--from", "../escape"),
            ("--from", "vaio", "--repo", "/tmp/some-repo"),
            ("--no-such-flag",),
        ]
        for bad_args in bad_cases:
            res = self.restore(*bad_args)
            self.assertNotEqual(res.returncode, 0, f"Expected failure for {bad_args}")

        # Real restore using --repo (without [gdrive] in rclone.conf!)
        vaio_repo = self._build_multi_device_snapshot("vaio-home")
        empty_rclone = self.case_directory / "empty-rclone.conf"
        empty_rclone.write_text("", encoding="utf-8")
        no_gdrive_env = dict(self.environment, RCLONE_CONFIG=str(empty_rclone))
        repo_target = self.case_directory / "by-repo"
        res_repo = self.restore(
            "--repo", str(vaio_repo), str(repo_target), include_default_target=False, environment=no_gdrive_env
        )
        self.assertEqual(res_repo.returncode, 0, res_repo.stdout + res_repo.stderr)
        self.assertTrue((repo_target / "home" / "mitac" / "Documents" / "notes.txt").is_file())

        # Hostname resolution when RESTORE_HOST is absent
        res_script = (
            'source "$1"; '
            'resolve_repository "" ""; echo "|"; '
            'RESTORE_HOST=NixOS resolve_repository "" ""; echo "|"; '
            'RESTORE_HOST=chromebook resolve_repository "" ""; echo "|"; '
            'RESTORE_HOST=galleria-mitac resolve_repository "" ""; echo "|"; '
            'RESTORE_HOST=chromebook resolve_repository "vaio" ""'
        )
        shim_bin = self.case_directory / "uname-bin"
        shim_bin.mkdir(exist_ok=True)
        uname_shim = shim_bin / "uname"
        uname_shim.write_text("#!/usr/bin/env bash\necho NixOS\n", encoding="utf-8")
        uname_shim.chmod(0o700)
        clean_env = {k: v for k, v in self.environment.items() if k != "RESTORE_HOST"}
        clean_env["PATH"] = f"{shim_bin}:{clean_env['PATH']}"
        res_u = subprocess.run(
            ["bash", "-c", res_script, "resolve-test", str(SCRIPT)],
            env=clean_env,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(res_u.returncode, 0, res_u.stderr)
        parts = [line for line in res_u.stdout.replace("|\n", "|").split("|") if line]
        self.assertEqual(
            parts,
            [
                "rclone:gdrive:restic/mitac-home",
                "rclone:gdrive:restic/mitac-home",
                "rclone:gdrive:restic/chromebook-home",
                "rclone:gdrive:restic/galleria-home",
                "rclone:gdrive:restic/vaio-home",
            ],
        )

    def test_new_device_extract_dir_scrubs_collisions_and_keeps_portable_data(self):
        self._build_multi_device_snapshot("vaio-home")
        result = self.restore("--from", "vaio", "--new-device")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        self.assertIn("新規端末 (--new-device)", result.stdout)
        self.assertIn("rclone:gdrive:restic/vaio-home", result.stderr)

        t_home = self.target / "home" / "mitac"
        t_sys = self.target / "run" / "restic-backups-home" / "system"

        # System VPN / BT / legacy NM staging all removed under --new-device
        for dropped_sys in ("tailscale", "cloudflare-warp", "bluetooth", "nm-connections"):
            self.assertFalse((t_sys / dropped_sys).exists(), dropped_sys)

        # Portable / preserved paths
        for kept in (
            "Documents/notes.txt",
            ".ssh/id_ed25519",
            ".config/gh/hosts.yml",
            ".local/share/keyrings/login.keyring",
            ".config/lan-mouse/config.toml",
            ".local/share/dev.mandre.rquickshare/.settings.json",
            ".parsec/config.json",
            ".config/vivaldi/Default/Bookmarks",
            ".config/vivaldi/Default/Notes",
            ".config/Cursor/User/settings.json",
            ".codex/config.toml",
            ".codex/skills/custom/SKILL.md",
            ".config/discord/settings.json",
            ".local/share/Steam/config/libraryfolders.vdf",
            ".gemini/antigravity-cli/settings.json",
            ".local/share/opencode/opencode.db",
            ".mozilla/firefox/abc.default-release/places.sqlite",
        ):
            self.assertTrue((t_home / kept).exists(), f"Missing preserved path: {kept}")

        # Scrubbed paths
        for removed in (
            ".local/share/rbw",
            ".cache/rbw",
            ".config/rbw",
            ".local/share/app.uniclipboard.desktop",
            ".local/state/app.uniclipboard.desktop",
            ".config/lan-mouse/lan-mouse.pem",
            ".local/share/org.localsend.localsend_app/shared_preferences.json",
            ".local/share/dev.mandre.rquickshare/storage",
            ".local/share/dev.mandre.rquickshare/mediakeys",
            ".parsec-persistent",
            ".parsec/user.bin",
            ".parsec/appdata.json",
            ".config/vivaldi/Default/Cookies",
            ".config/vivaldi/Default/Login Data",
            ".config/vivaldi/Default/GCM Store",
            ".config/vivaldi/Default/Sync Data",
            ".config/vivaldi/Default/trusted_vault.pb",
            ".config/vivaldi/Default/AccountBookmarks",
            ".config/vivaldi/Default/Sessions",
            ".config/Cursor/machineid",
            ".config/Cursor/Cookies",
            ".config/Cursor/Local Storage",
            ".config/Cursor/SingletonLock",
            ".config/Cursor/User/globalStorage/anysphere.cursor-agent-host",
            ".config/Cursor/User/globalStorage/mcp-oauth-attempts",
            ".codex/auth.json",
            ".codex/installation_id",
            ".codex/state_5.sqlite",
            ".codex/..codex-global-state.json.tmp-1",
            ".config/Codex/.codex-tpp-local-executor-installation-id",
            ".config/Codex/Cookies",
            ".config/Codex/Default/Cookies",
            ".config/Grok Bot/sand-secrets.json",
            ".config/Grok Bot/sand-client-persistence",
            ".config/Grok Bot/Cookies",
            ".config/discord/Cookies",
            ".config/discord/Local Storage",
            ".local/share/Steam/ssfn123456",
            ".local/share/Steam/config/loginusers.vdf",
            ".gemini/antigravity-cli/installation_id",
            ".local/share/opencode/auth.json",
            ".mozilla/firefox/abc.default-release/signedInUser.json",
            ".mozilla/firefox/abc.default-release/cookies.sqlite",
        ):
            self.assertFalse((t_home / removed).exists(), f"Should be removed: {removed}")

        # Structured JSON / SQLite / VDF verification
        viv_ls = json.loads((t_home / ".config/vivaldi/Local State").read_text(encoding="utf-8"))
        self.assertNotIn("user_experience_metrics", viv_ls)
        self.assertNotIn("signin", viv_ls)
        self.assertNotIn("unique_user_id", viv_ls["vivaldi"])
        self.assertIn("profile", viv_ls)

        viv_pref = json.loads((t_home / ".config/vivaldi/Default/Preferences").read_text(encoding="utf-8"))
        for k in ("sync", "invalidation", "gcm", "gaia_cookie"):
            self.assertNotIn(k, viv_pref)
        self.assertNotIn("vivaldi_account", viv_pref["vivaldi"])
        self.assertTrue(viv_pref["vivaldi"]["tabs"]["vertical"])

        cur_store = json.loads((t_home / ".config/Cursor/User/globalStorage/storage.json").read_text(encoding="utf-8"))
        self.assertFalse(any(k.startswith("telemetry.") for k in cur_store))
        self.assertEqual(cur_store["theme"], "Default Dark+")

        con = sqlite3.connect(str(t_home / ".config/Cursor/User/globalStorage/state.vscdb"))
        keys = {row[0] for row in con.execute("SELECT key FROM ItemTable").fetchall()}
        con.close()
        self.assertEqual(keys, {"anysphere.remote-ssh", "workbench.colorTheme"})

        vdf = (t_home / ".local/share/Steam/config/config.vdf").read_text(encoding="utf-8")
        self.assertNotIn('"Accounts"', vdf)
        self.assertNotIn('"ConnectCache"', vdf)
        self.assertIn('"ShaderCacheManager"', vdf)
        self.assertIn('"depots"', vdf)

    def test_new_device_in_place_preserves_mysettings_rbw_rclone_and_skips_vpn_bt(self):
        self._build_multi_device_snapshot("vaio-home")

        restore_root = self.case_directory / "new-chromebook-root"
        target_home = restore_root / "home" / "mitac"
        target_home.mkdir(parents=True)
        # Fresh btrfs hardware-configuration & git checkout on target Chromebook
        (target_home / "MySettings" / ".git").mkdir(parents=True)
        (target_home / "MySettings" / ".git" / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
        hw_cfg = target_home / "MySettings" / "hosts" / "chromebook" / "hardware-configuration.nix"
        hw_cfg.parent.mkdir(parents=True)
        hw_cfg.write_text("# fresh-btrfs-chromebook\n", encoding="utf-8")

        # Existing rbw device_id and rclone.conf on target machine
        rbw_dev = target_home / ".local" / "share" / "rbw" / "device_id"
        rbw_dev.parent.mkdir(parents=True)
        rbw_dev.write_text("fresh-chromebook-rbw-id", encoding="utf-8")
        rclone_conf = target_home / ".config" / "rclone" / "rclone.conf"
        rclone_conf.parent.mkdir(parents=True)
        rclone_conf.write_text("[gdrive]\ntype = local\n# chromebook-rclone\n", encoding="utf-8")
        rclone_conf.chmod(0o600)

        # Pre-existing target tailscale dir stays untouched (not overwritten by VAIO state)
        ts_local = restore_root / "var" / "lib" / "tailscale" / "local.state"
        ts_local.parent.mkdir(parents=True)
        ts_local.write_text("chromebook-ts", encoding="utf-8")

        shim_dir = self.case_directory / "sudo-bin"
        shim_dir.mkdir()
        sudo_log = self.case_directory / "sudo.log"
        write_sudo_shim(shim_dir)
        stage_parent = self.case_directory / "stage"
        stage_parent.mkdir()

        env = dict(
            self.environment,
            PATH=f"{shim_dir}:{self.environment['PATH']}",
            RCLONE_CONFIG=str(rclone_conf),
            RESTORE_ROOT=str(restore_root),
            RESTORE_STAGE_PARENT=str(stage_parent),
            SUDO_LOG=str(sudo_log),
        )
        res = self.restore("--from", "vaio", "--new-device", include_default_target=False, environment=env)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn(SUCCESS, res.stdout)

        # Critical in-place protections
        self.assertEqual(hw_cfg.read_text(encoding="utf-8"), "# fresh-btrfs-chromebook\n")
        self.assertEqual(rbw_dev.read_text(encoding="utf-8"), "fresh-chromebook-rbw-id")
        self.assertIn("chromebook-rclone", rclone_conf.read_text(encoding="utf-8"))
        self.assertEqual(ts_local.read_text(encoding="utf-8"), "chromebook-ts")
        self.assertFalse((restore_root / "var" / "lib" / "tailscale" / "tailscaled.state").exists())
        self.assertFalse((restore_root / "var" / "lib" / "cloudflare-warp").exists())
        self.assertFalse((restore_root / "var" / "lib" / "bluetooth").exists())

        # Restored home data; legacy NM profiles in snapshots are no longer applied (agenix owns them)
        self.assertEqual((target_home / "Documents" / "notes.txt").read_text(encoding="utf-8"), "vaio-note\n")
        nm_restored = restore_root / "etc" / "NetworkManager" / "system-connections" / "corp.nmconnection"
        self.assertFalse(nm_restored.exists())
        sudo_calls = sudo_log.read_text(encoding="utf-8") if sudo_log.exists() else ""
        self.assertNotIn("NetworkManager", sudo_calls)
        self.assertNotIn("tailscale", sudo_calls)
        self.assertNotIn("systemctl", sudo_calls)
        self.assertNotIn("nmcli", sudo_calls)


class RestorePromptTest(unittest.TestCase):
    """Exercise interactive rbw/rclone/password setup without requiring real Google/Bitwarden/restic."""

    FAKE_HASH = "a" * 64

    @classmethod
    def setUpClass(cls):
        for tool in ("rclone", "jq", "bash"):
            if not shutil.which(tool):
                raise RuntimeError(f"Required test dependency is missing: {tool}")
        cls.real_rclone = shutil.which("rclone")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="restore-prompt-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.rbw_state = self.root / "rbw-state"
        self.rbw_state.mkdir()
        self.rbw_log = self.root / "rbw.log"
        self.target = self.root / "target-restore"
        self.capture = self.root / "captured.txt"
        self.sudo_log = self.root / "sudo.log"
        self.stage_parent = self.root / "var-tmp"
        self.stage_parent.mkdir()
        self.install_shims()
        self.environment = {
            key: value
            for key, value in os.environ.items()
            if (
                not key.startswith(
                    ("RESTIC_", "RCLONE_", "XDG_CONFIG_HOME", "RESTORE_", "RBW_")
                )
                or key == "RESTORE_HELPER_BIN"
            )
            and key not in ("DISPLAY", "WAYLAND_DISPLAY")
        }
        self.environment.update(
            HOME=str(self.home),
            PATH=f"{self.bin}:{os.environ['PATH']}",
            REAL_RCLONE=self.real_rclone,
            CAPTURE_FILE=str(self.capture),
            SUDO_LOG=str(self.sudo_log),
            RESTORE_STAGE_PARENT=str(self.stage_parent),
            RESTORE_NO_RBW="1",
            RESTORE_HOST="mitac",
            RBW_STATE_DIR=str(self.rbw_state),
            RBW_LOG=str(self.rbw_log),
            FAKE_HASH=self.FAKE_HASH,
        )

    def rbw_env(self, **extra):
        env = {k: v for k, v in self.environment.items() if k != "RESTORE_NO_RBW"}
        env.update(extra)
        return env

    def write_rbw_item(self, data, filename="item.json"):
        path = self.rbw_state / filename
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def write_rbw_config(self, cfg):
        conf = self.rbw_state / "config.json"
        conf.write_text(json.dumps(cfg), encoding="utf-8")
        return conf

    def read_rbw_config(self):
        return json.loads((self.rbw_state / "config.json").read_text(encoding="utf-8"))

    def read_rbw_log(self):
        if not self.rbw_log.exists():
            return []
        return self.rbw_log.read_text(encoding="utf-8").splitlines()

    def install_shims(self):
        write_sudo_shim(self.bin)

        for pin_name in ("pinentry-qt", "pinentry-curses"):
            pin_shim = self.bin / pin_name
            pin_shim.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            pin_shim.chmod(0o700)

        rbw_shim = self.bin / "rbw"
        rbw_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'state=${RBW_STATE_DIR:?}\n'
            'mkdir -p "$state"\n'
            'conf="${state}/config.json"\n'
            '[[ -f $conf ]] || printf "{}" > "$conf"\n'
            'log="${RBW_LOG:-$state/rbw.log}"\n'
            'printf "%s\\n" "$*" >> "$log"\n'
            'cmd=${1:-}\n'
            'shift || true\n'
            'case "$cmd" in\n'
            '  config)\n'
            '    sub=${1:-}\n'
            '    shift || true\n'
            '    case "$sub" in\n'
            '      show)\n'
            '        cat "$conf"\n'
            '        ;;\n'
            '      set)\n'
            '        key=${1:-}\n'
            '        val=${2:-}\n'
            '        tmp=$(mktemp "$state/config.XXXXXX")\n'
            '        jq --arg k "$key" --arg v "$val" \'.[$k] = $v\' "$conf" > "$tmp"\n'
            '        mv -f "$tmp" "$conf"\n'
            '        ;;\n'
            '      *)\n'
            '        exit 1\n'
            '        ;;\n'
            '    esac\n'
            '    ;;\n'
            '  stop-agent)\n'
            '    exit 0\n'
            '    ;;\n'
            '  unlocked)\n'
            '    [[ -f "$state/unlocked" ]]\n'
            '    ;;\n'
            '  register)\n'
            '    if [[ ${RBW_SHIM_REGISTER_FAIL:-0} == 1 ]]; then\n'
            '      exit 1\n'
            '    fi\n'
            '    touch "$state/registered"\n'
            '    ;;\n'
            '  login)\n'
            '    if [[ ${RBW_SHIM_NEED_REGISTER:-0} == 1 && ! -f "$state/registered" ]]; then\n'
            '      printf "rbw login: device registration required\\n" >&2\n'
            '      exit 1\n'
            '    fi\n'
            '    if [[ ${RBW_SHIM_LOGIN_FAIL:-0} == 1 ]]; then\n'
            '      printf "rbw login: failed\\n" >&2\n'
            '      exit 1\n'
            '    fi\n'
            '    ;;\n'
            '  unlock)\n'
            '    if [[ ${RBW_SHIM_UNLOCK_FAIL:-0} == 1 ]]; then\n'
            '      printf "rbw unlock: failed\\n" >&2\n'
            '      exit 1\n'
            '    fi\n'
            '    touch "$state/unlocked"\n'
            '    ;;\n'
            '  sync)\n'
            '    if [[ ${RBW_SHIM_SYNC_FAIL:-0} == 1 ]]; then\n'
            '      printf "rbw sync: simulated error\\n" >&2\n'
            '      exit 1\n'
            '    fi\n'
            '    if [[ -f "$state/first-sync-done" ]]; then\n'
            '      if [[ -n ${RBW_RESYNC_ITEM_FILE:-} && -f ${RBW_RESYNC_ITEM_FILE} ]]; then\n'
            '        cp -f "$RBW_RESYNC_ITEM_FILE" "$state/item.json"\n'
            '      fi\n'
            '    else\n'
            '      touch "$state/first-sync-done"\n'
            '    fi\n'
            '    ;;\n'
            '  get)\n'
            '    raw=0\n'
            '    if [[ ${1:-} == --raw ]]; then\n'
            '      raw=1\n'
            '      shift\n'
            '    fi\n'
            '    item=${1:-}\n'
            '    [[ -f "$state/unlocked" ]] || { printf "rbw get: vault is locked\\n" >&2; exit 1; }\n'
            '    expected_item=${RBW_EXPECTED_ITEM:-restic-home}\n'
            '    if [[ $item != "$expected_item" || ! -f "$state/item.json" ]]; then\n'
            '      printf "rbw get: no entry found for %s\\n" "$item" >&2\n'
            '      exit 1\n'
            '    fi\n'
            '    if (( raw == 1 )); then\n'
            '      cat "$state/item.json"\n'
            '    else\n'
            '      jq -r \'.data.password // empty\' "$state/item.json"\n'
            '    fi\n'
            '    ;;\n'
            '  *)\n'
            '    printf "unexpected rbw subcommand: %s\\n" "$cmd" >&2\n'
            '    exit 1\n'
            '    ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        rbw_shim.chmod(0o700)

        rclone_shim = self.bin / "rclone"
        rclone_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'if [[ ${1:-} == about && ${2:-} == gdrive: ]]; then\n'
            '  if [[ -n ${SIMULATE_ABOUT_REQUIRE_TOKEN:-} ]]; then\n'
            '    rt=$(RCLONE_CONFIG="$RCLONE_CONFIG" "$REAL_RCLONE" config dump 2>/dev/null '
            '| jq -r ".gdrive.token // empty | fromjson? // {} | .refresh_token // empty")\n'
            '    if [[ $rt != "$SIMULATE_ABOUT_REQUIRE_TOKEN" ]]; then\n'
            '      printf "simulated invalid_grant for refresh_token=%s\\n" "$rt" >&2\n'
            '      exit 1\n'
            '    fi\n'
            '  fi\n'
            '  printf "Total: 100 GiB\\n"\n'
            '  exit 0\n'
            'fi\n'
            'if [[ ${1:-} == config && ${2:-} == reconnect && ${3:-} == gdrive: ]]; then\n'
            '  if [[ -n ${SIMULATE_OAUTH_TOKEN:-} ]]; then\n'
            '    cid=$(RCLONE_CONFIG="$RCLONE_CONFIG" "$REAL_RCLONE" config dump | jq -r ".gdrive.client_id")\n'
            '    csec=$(RCLONE_CONFIG="$RCLONE_CONFIG" "$REAL_RCLONE" config dump | jq -r ".gdrive.client_secret")\n'
            '    "$REAL_RCLONE" config create gdrive drive '
            'client_id "$cid" client_secret "$csec" scope drive '
            'token "$SIMULATE_OAUTH_TOKEN" config_refresh_token false config_is_local false >/dev/null\n'
            '    exit 0\n'
            '  fi\n'
            '  exit 1\n'
            'fi\n'
            'exec "$REAL_RCLONE" "$@"\n',
            encoding="utf-8",
        )
        rclone_shim.chmod(0o700)

        restic_shim = self.bin / "restic"
        restic_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'case "${1:-}" in\n'
            '  snapshots)\n'
            '    if [[ ${2:-} == --json && ${3:-} == latest ]]; then\n'
            '      expected="${EXPECTED_RESTIC_PASSWORD:-correct-pw}"\n'
            '      if [[ ${RESTIC_PASSWORD:-} != "$expected" ]]; then\n'
            '        printf "Fatal: wrong password or no key found\\n" >&2\n'
            '        exit 1\n'
            '      fi\n'
            '      printf "[{\\"id\\":\\"%s\\"}]\\n" "$FAKE_HASH"\n'
            '    fi\n'
            '    ;;\n'
            '  stats)\n'
            '    printf "{\\"total_size\\":1024}\\n"\n'
            '    ;;\n'
            '  restore)\n'
            '    if [[ ${SIMULATE_RESTORE_FAIL:-0} == 1 ]]; then\n'
            '      printf "simulated restore failure\\n" >&2\n'
            '      exit 23\n'
            '    fi\n'
            '    {\n'
            '      printf "REPO=%s\\n" "${RESTIC_REPOSITORY:-}"\n'
            '      printf "RCLONE_CONFIG=%s\\n" "${RCLONE_CONFIG:-}"\n'
            '      printf "PW_LEN=%s\\n" "${#RESTIC_PASSWORD}"\n'
            '      printf "PW=%s\\n" "${RESTIC_PASSWORD:-}"\n'
            '      printf "STAGE_DIR=%s\\n" "${4:-}"\n'
            '    } > "$CAPTURE_FILE"\n'
            '    if [[ -n ${FIXTURE_STAGE_TREE:-} ]]; then\n'
            '      cp -a -- "${FIXTURE_STAGE_TREE}/." "$4/"\n'
            '    else\n'
            '      mkdir -p "$4/home/mitac"\n'
            '    fi\n'
            '    ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        restic_shim.chmod(0o700)

    def dump_gdrive(self, config_path):
        raw = subprocess.check_output(
            [self.real_rclone, "config", "dump"],
            env=dict(self.environment, RCLONE_CONFIG=str(config_path)),
            text=True,
        )
        return json.loads(raw)["gdrive"]

    def test_non_tty_missing_gdrive_fails_fast(self):
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=self.environment,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("リモート gdrive: が", result.stderr)
        self.assertIn("見つかりません", result.stderr)
        self.assertFalse((self.home / ".config" / "rclone" / "rclone.conf").exists())

    def test_pty_configures_gdrive_from_refresh_token_and_restores(self):
        env = dict(
            self.environment,
            EXPECTED_RESTIC_PASSWORD="secret pass with spaces",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//rt=hello",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Google OAuth client_id:", "  cid=abc  "),
                ("Google OAuth client_secret:", "  csec=xyz  "),
                ("Google OAuth refresh_token", "  1//rt=hello  "),
                ("restic 暗号化パスワードを入力してください", "secret pass with spaces"),
            ],
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)

        conf = self.home / ".config" / "rclone" / "rclone.conf"
        self.assertTrue(conf.is_file())
        self.assertEqual(stat.S_IMODE(conf.stat().st_mode), 0o600)

        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["type"], "drive")
        self.assertEqual(gdrive["scope"], "drive")
        self.assertEqual(gdrive["client_id"], "cid=abc")
        self.assertEqual(gdrive["client_secret"], "csec=xyz")
        token = json.loads(gdrive["token"])
        self.assertEqual(token["refresh_token"], "1//rt=hello")
        self.assertEqual(token["access_token"], "x")
        self.assertEqual(token["token_type"], "Bearer")
        self.assertEqual(token["expiry"], "2000-01-01T00:00:00Z")

        captured = self.capture.read_text(encoding="utf-8")
        self.assertIn("REPO=rclone:gdrive:restic/mitac-home\n", captured)
        self.assertIn(f"RCLONE_CONFIG={conf}\n", captured)
        self.assertIn("PW=secret pass with spaces\n", captured)

    def test_pty_validates_token_json_and_normalizes_minimal_object(self):
        env = dict(
            self.environment,
            EXPECTED_RESTIC_PASSWORD="pw1",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//min-tok",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Google OAuth client_id:", "cid-1"),
                ("Google OAuth client_secret:", "csec-1"),
                ("Google OAuth refresh_token", "{not-json"),
                ("token JSON の形式が不正です", "{}"),
                ("token JSON の形式が不正です", '{"refresh_token":"1//min-tok"}'),
                ("restic 暗号化パスワードを入力してください", "pw1"),
            ],
        )
        self.assertEqual(consumed, 6, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)

        conf = self.home / ".config" / "rclone" / "rclone.conf"
        token = json.loads(self.dump_gdrive(conf)["token"])
        self.assertEqual(token["refresh_token"], "1//min-tok")
        self.assertEqual(token["access_token"], "x")
        self.assertEqual(token["token_type"], "Bearer")

    def test_pty_probe_failure_reenter_keeps_existing_client_fields(self):
        conf = self.home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.touch()
        conf.chmod(0o600)
        subprocess.run(
            [
                self.real_rclone,
                "config",
                "create",
                "gdrive",
                "drive",
                "client_id",
                "existing-client-id-123456",
                "client_secret",
                "existing-secret-789",
                "scope",
                "drive",
                "token",
                json.dumps(
                    {
                        "access_token": "x",
                        "token_type": "Bearer",
                        "refresh_token": "1//stale",
                        "expiry": "2000-01-01T00:00:00Z",
                    }
                ),
                "config_refresh_token",
                "false",
                "config_is_local",
                "false",
            ],
            env=dict(self.environment, RCLONE_CONFIG=str(conf)),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        env = dict(
            self.environment,
            EXPECTED_RESTIC_PASSWORD="pw2",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//fresh-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("[b/r/o/t/q]:", "r"),
                ("[Enter で維持: existing-cli...]:", ""),
                ("[Enter で既存値を維持]:", ""),
                ("Google OAuth refresh_token", "1//fresh-rt"),
                ("restic 暗号化パスワードを入力してください", "pw2"),
            ],
        )
        self.assertEqual(consumed, 5, output)
        self.assertEqual(rc, 0, output)
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "existing-client-id-123456")
        self.assertEqual(gdrive["client_secret"], "existing-secret-789")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//fresh-rt")

    def test_pty_probe_failure_oauth_reconnect_recovers(self):
        conf = self.home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.touch()
        conf.chmod(0o600)
        subprocess.run(
            [
                self.real_rclone,
                "config",
                "create",
                "gdrive",
                "drive",
                "client_id",
                "cid-keep",
                "client_secret",
                "csec-keep",
                "scope",
                "drive",
                "token",
                json.dumps(
                    {
                        "access_token": "x",
                        "token_type": "Bearer",
                        "refresh_token": "1//revoked",
                        "expiry": "2000-01-01T00:00:00Z",
                    }
                ),
                "config_refresh_token",
                "false",
                "config_is_local",
                "false",
            ],
            env=dict(self.environment, RCLONE_CONFIG=str(conf)),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        new_token = json.dumps(
            {
                "access_token": "new-acc",
                "token_type": "Bearer",
                "refresh_token": "1//reconnected",
                "expiry": "2031-01-01T00:00:00Z",
            }
        )
        env = dict(
            self.environment,
            EXPECTED_RESTIC_PASSWORD="pw-o",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//reconnected",
            SIMULATE_OAUTH_TOKEN=new_token,
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("[b/r/o/t/q]:", "o"),
                ("restic 暗号化パスワードを入力してください", "pw-o"),
            ],
        )
        self.assertEqual(consumed, 2, output)
        self.assertEqual(rc, 0, output)
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "cid-keep")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//reconnected")

    def test_pty_accepts_full_token_json_verbatim(self):
        full_token = {
            "access_token": "ya29.existing-token",
            "token_type": "Bearer",
            "refresh_token": "1//full-tok",
            "expiry": "2026-05-01T12:00:00Z",
        }
        env = dict(
            self.environment,
            EXPECTED_RESTIC_PASSWORD="pw-full",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//full-tok",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Google OAuth client_id:", "cid-full"),
                ("Google OAuth client_secret:", "csec-full"),
                ("Google OAuth refresh_token", json.dumps(full_token)),
                ("restic 暗号化パスワードを入力してください", "pw-full"),
            ],
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        conf = self.home / ".config" / "rclone" / "rclone.conf"
        self.assertEqual(json.loads(self.dump_gdrive(conf)["token"]), full_token)

    def test_pty_blank_refresh_token_uses_interactive_oauth(self):
        oauth_token = json.dumps(
            {
                "access_token": "oauth-access",
                "token_type": "Bearer",
                "refresh_token": "1//oauth-rt",
                "expiry": "2030-01-01T00:00:00Z",
            }
        )
        env = dict(
            self.environment,
            EXPECTED_RESTIC_PASSWORD="pw3",
            SIMULATE_OAUTH_TOKEN=oauth_token,
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//oauth-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Google OAuth client_id:", "cid-oauth"),
                ("Google OAuth client_secret:", "csec-oauth"),
                ("Google OAuth refresh_token", ""),
                ("restic 暗号化パスワードを入力してください", "pw3"),
            ],
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        self.assertIn("gdrive: の対話式 OAuth 認証を開始します。", output)
        conf = self.home / ".config" / "rclone" / "rclone.conf"
        self.assertEqual(stat.S_IMODE(conf.stat().st_mode), 0o600)
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//oauth-rt")

    def test_pty_legacy_rclone_conf_fallback_and_password_retry(self):
        legacy_conf = self.home / ".rclone.conf"
        legacy_conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")
        legacy_conf.chmod(0o600)
        env = dict(self.environment, EXPECTED_RESTIC_PASSWORD="right-password")
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-test",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("restic 暗号化パスワードを入力してください", "wrong-pw"),
                ("パスワードを再入力しますか？ [Y/n]", ""),
                ("入力は非表示）:", "right-password"),
            ],
        )
        self.assertEqual(consumed, 3, output)
        self.assertEqual(rc, 0, output)
        self.assertNotIn("Google OAuth client_id", output)
        self.assertIn(f"RCLONE_CONFIG={legacy_conf}\n", self.capture.read_text(encoding="utf-8"))

    def make_writable_tree(self, root_path):
        if not root_path.exists():
            return
        for dirpath, _, filenames in os.walk(root_path, topdown=True):
            os.chmod(dirpath, 0o700)
            for fname in filenames:
                fpath = Path(dirpath) / fname
                if not fpath.is_symlink():
                    os.chmod(fpath, 0o600)

    def test_pty_in_place_restores_all_locations_and_preserves_new_rclone(self):
        restore_root = self.root / "restore-root"
        target_home = restore_root / "home" / "mitac"
        (target_home / "MySettings").mkdir(parents=True)
        (target_home / "MySettings" / "existing.txt").write_text(
            "stale checkout\n", encoding="utf-8"
        )
        (target_home / "unbacked-local-keep.txt").write_text(
            "keep unbacked\n", encoding="utf-8"
        )
        outside_dir = self.root / "outside-nix-store"
        outside_dir.mkdir()
        (outside_dir / "store-file.txt").write_text("from store\n", encoding="utf-8")
        (target_home / "hm-dir-link").symlink_to(outside_dir)
        (target_home / "dir-becomes-file").mkdir()
        (target_home / "dir-becomes-file" / "nested.txt").write_text(
            "old dir\n", encoding="utf-8"
        )
        ro_target = target_home / "ro_existing"
        ro_target.mkdir()
        (ro_target / "item").write_text("old secret\n", encoding="utf-8")
        (ro_target / "item").chmod(0o400)
        ro_target.chmod(0o500)

        nm_dest = restore_root / "etc" / "NetworkManager" / "system-connections"
        nm_dest.mkdir(parents=True)
        (nm_dest / "current.nmconnection").write_text("current wifi\n", encoding="utf-8")

        fixture = self.root / "fixture-stage"
        self.addCleanup(self.make_writable_tree, restore_root)
        self.addCleanup(self.make_writable_tree, fixture)
        (fixture / "home" / "mitac" / "MySettings").mkdir(parents=True)
        (fixture / "home" / "mitac" / "MySettings" / "existing.txt").write_text(
            "restored checkout\n", encoding="utf-8"
        )
        (fixture / "home" / "mitac" / "hm-dir-link").mkdir(parents=True)
        (fixture / "home" / "mitac" / "hm-dir-link" / "real.txt").write_text(
            "inside restored dir\n", encoding="utf-8"
        )
        (fixture / "home" / "mitac" / "dir-becomes-file").write_text(
            "now a file\n", encoding="utf-8"
        )
        ro_src = fixture / "home" / "mitac" / "ro_existing"
        ro_src.mkdir(parents=True)
        (ro_src / "item").write_text("new secret\n", encoding="utf-8")
        (ro_src / "item").chmod(0o400)
        ro_src.chmod(0o500)
        (fixture / "home" / "mitac" / ".local" / "share" / "fonts" / "hiragino-otf").mkdir(parents=True)
        (fixture / "home" / "mitac" / ".local" / "share" / "fonts" / "hiragino-otf" / "Hiragino.otf").write_bytes(
            b"OTF\x00data"
        )
        (fixture / "home" / "mitac" / ".config" / "rclone").mkdir(parents=True)
        (fixture / "home" / "mitac" / ".config" / "rclone" / "rclone.conf").write_text(
            "[gdrive]\ntype = drive\n# stale snapshot config\n", encoding="utf-8"
        )

        sys_src = fixture / "run" / "restic-backups-home" / "system"
        (sys_src / "nm-connections").mkdir(parents=True)
        (sys_src / "nm-connections" / "home-wifi.nmconnection").write_text(
            "[connection]\nid=home\n", encoding="utf-8"
        )
        (sys_src / "bluetooth" / "AA:BB").mkdir(parents=True)
        (sys_src / "bluetooth" / "AA:BB" / "info").write_text(
            "[General]\nName=Headphones\n", encoding="utf-8"
        )
        (sys_src / "cloudflare-warp").mkdir(parents=True)
        (sys_src / "tailscale").mkdir(parents=True)
        (sys_src / "tailscale" / "tailscaled.state").write_text(
            "ts-state\n", encoding="utf-8"
        )

        env = dict(
            self.environment,
            HOME=str(target_home),
            RESTORE_ROOT=str(restore_root),
            FIXTURE_STAGE_TREE=str(fixture),
            EXPECTED_RESTIC_PASSWORD="pw-inplace",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//fresh-inplace-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-inplace",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Google OAuth client_id:", "cid-inplace"),
                ("Google OAuth client_secret:", "csec-inplace"),
                ("Google OAuth refresh_token", "1//fresh-inplace-rt"),
                ("restic 暗号化パスワードを入力してください", "pw-inplace"),
            ],
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertIn("--impure", output)

        self.assertEqual(
            (target_home / "MySettings" / "existing.txt").read_text(encoding="utf-8"),
            "restored checkout\n",
        )
        self.assertEqual(
            (target_home / "unbacked-local-keep.txt").read_text(encoding="utf-8"),
            "keep unbacked\n",
        )
        self.assertFalse((target_home / "hm-dir-link").is_symlink())
        self.assertEqual(
            (target_home / "hm-dir-link" / "real.txt").read_text(encoding="utf-8"),
            "inside restored dir\n",
        )
        self.assertEqual(
            (outside_dir / "store-file.txt").read_text(encoding="utf-8"),
            "from store\n",
        )
        self.assertTrue((target_home / "dir-becomes-file").is_file())
        self.assertEqual(
            (target_home / "dir-becomes-file").read_text(encoding="utf-8"),
            "now a file\n",
        )
        self.assertEqual(
            (target_home / "ro_existing" / "item").read_text(encoding="utf-8"),
            "new secret\n",
        )
        self.assertEqual(stat.S_IMODE((target_home / "ro_existing" / "item").stat().st_mode), 0o400)
        self.assertEqual(stat.S_IMODE((target_home / "ro_existing").stat().st_mode), 0o500)
        self.assertEqual(
            (target_home / ".local" / "share" / "fonts" / "hiragino-otf" / "Hiragino.otf").read_bytes(),
            b"OTF\x00data",
        )

        rclone_conf = target_home / ".config" / "rclone" / "rclone.conf"
        self.assertEqual(stat.S_IMODE(rclone_conf.stat().st_mode), 0o600)
        gdrive = self.dump_gdrive(rclone_conf)
        self.assertEqual(gdrive["client_id"], "cid-inplace")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//fresh-inplace-rt")

        self.assertFalse((nm_dest / "home-wifi.nmconnection").exists())
        self.assertEqual(
            (nm_dest / "current.nmconnection").read_text(encoding="utf-8"),
            "current wifi\n",
        )
        self.assertEqual(
            (restore_root / "var/lib/bluetooth/AA:BB/info").read_text(encoding="utf-8"),
            "[General]\nName=Headphones\n",
        )
        self.assertFalse((restore_root / "var/lib/tailscale/tailscaled.state").exists())
        self.assertFalse((restore_root / "var/lib/cloudflare-warp").exists())

        sudo_calls = self.sudo_log.read_text(encoding="utf-8")
        self.assertIn(f"chown -R root:root -- {restore_root}/var/lib/bluetooth", sudo_calls)
        self.assertNotIn("NetworkManager", sudo_calls)
        self.assertNotIn("tailscale", sudo_calls)
        self.assertNotIn("cloudflare-warp", sudo_calls)
        self.assertNotIn("systemctl", sudo_calls)
        self.assertNotIn("nmcli", sudo_calls)
        self.assertEqual(list(self.stage_parent.iterdir()), [])

    def test_pty_oauth_reconnect_in_place_preserves_reconnected_rclone(self):
        restore_root = self.root / "restore-root"
        target_home = restore_root / "home" / "mitac"
        conf = target_home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.touch()
        conf.chmod(0o600)
        subprocess.run(
            [
                self.real_rclone,
                "config",
                "create",
                "gdrive",
                "drive",
                "client_id",
                "cid-keep",
                "client_secret",
                "csec-keep",
                "scope",
                "drive",
                "token",
                json.dumps(
                    {
                        "access_token": "x",
                        "token_type": "Bearer",
                        "refresh_token": "1//revoked",
                        "expiry": "2000-01-01T00:00:00Z",
                    }
                ),
                "config_refresh_token",
                "false",
                "config_is_local",
                "false",
            ],
            env=dict(self.environment, RCLONE_CONFIG=str(conf)),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )

        fixture = self.root / "fixture-stage"
        (fixture / "home" / "mitac" / ".config" / "rclone").mkdir(parents=True)
        (fixture / "home" / "mitac" / ".config" / "rclone" / "rclone.conf").write_text(
            "[gdrive]\ntype = drive\nclient_id = old-snap\n", encoding="utf-8"
        )

        new_token = json.dumps(
            {
                "access_token": "new-acc",
                "token_type": "Bearer",
                "refresh_token": "1//reconnected-inplace",
                "expiry": "2031-01-01T00:00:00Z",
            }
        )
        env = dict(
            self.environment,
            HOME=str(target_home),
            RESTORE_ROOT=str(restore_root),
            FIXTURE_STAGE_TREE=str(fixture),
            EXPECTED_RESTIC_PASSWORD="pw-rec",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//reconnected-inplace",
            SIMULATE_OAUTH_TOKEN=new_token,
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-reconnect-inplace",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("[b/r/o/t/q]:", "o"),
                ("restic 暗号化パスワードを入力してください", "pw-rec"),
            ],
        )
        self.assertEqual(consumed, 2, output)
        self.assertEqual(rc, 0, output)
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "cid-keep")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//reconnected-inplace")

    def test_in_place_overwrites_rclone_conf_when_existing_remote_reused(self):
        restore_root = self.root / "restore-root"
        target_home = restore_root / "home" / "mitac"
        conf = target_home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")
        conf.chmod(0o600)

        fixture = self.root / "fixture-stage"
        (fixture / "home" / "mitac" / ".config" / "rclone").mkdir(parents=True)
        snapshot_conf = "[gdrive]\ntype = drive\nclient_id = from-snapshot\n"
        (fixture / "home" / "mitac" / ".config" / "rclone" / "rclone.conf").write_text(
            snapshot_conf, encoding="utf-8"
        )

        env = dict(
            self.environment,
            HOME=str(target_home),
            RESTORE_ROOT=str(restore_root),
            FIXTURE_STAGE_TREE=str(fixture),
            RESTIC_PASSWORD="correct-pw",
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-overwrite-rclone",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(conf.read_text(encoding="utf-8"), snapshot_conf)

    def test_in_place_failure_leaves_original_locations_and_stage_intact(self):
        restore_root = self.root / "restore-root"
        target_home = restore_root / "home" / "mitac"
        conf = target_home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")
        conf.chmod(0o600)
        keep_file = target_home / "MySettings" / "keep.txt"
        keep_file.parent.mkdir(parents=True)
        keep_file.write_text("local state\n", encoding="utf-8")

        env = dict(
            self.environment,
            HOME=str(target_home),
            RESTORE_ROOT=str(restore_root),
            RESTIC_PASSWORD="correct-pw",
            SIMULATE_RESTORE_FAIL="1",
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "prompt-fail-inplace",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 23, result.stdout + result.stderr)
        self.assertEqual(keep_file.read_text(encoding="utf-8"), "local state\n")
        self.assertFalse(self.sudo_log.exists())
        staged_dirs = list(self.stage_parent.iterdir())
        self.assertEqual(len(staged_dirs), 1)
        self.assertTrue(staged_dirs[0].name.startswith("restore-mitac-"))

    def test_pty_rbw_auto_config_gui_custom_fields_verbatim_password_spaces(self):
        self.write_rbw_item(
            {
                "data": {"password": "  pw with leading and trailing spaces  "},
                "fields": [
                    {"name": "Client ID", "value": "  cid-from-field  "},
                    {"name": "client-secret", "value": " csec-from-field "},
                    {"name": "Refresh Token", "value": "1//field-rt"},
                ],
                "notes": (
                    "client_id: ignored-note-cid\n"
                    "client_secret: ignored-note-csec\n"
                    "refresh_token: 1//ignored-note-rt\n"
                ),
            }
        )
        env = self.rbw_env(
            DISPLAY=":0",
            EXPECTED_RESTIC_PASSWORD="  pw with leading and trailing spaces  ",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//field-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-gui-custom",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", ""),
                ("Bitwarden メールアドレス [Enter で mitac31709@gmail.com]:", ""),
            ],
        )
        self.assertEqual(consumed, 2, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertNotIn("Google OAuth client_id", output)
        self.assertNotIn("入力は非表示", output)

        rbw_cfg = self.read_rbw_config()
        self.assertEqual(rbw_cfg["email"], "mitac31709@gmail.com")
        self.assertEqual(rbw_cfg["base_url"], "https://api.bitwarden.eu")
        self.assertEqual(rbw_cfg["identity_url"], "https://identity.bitwarden.eu")
        self.assertEqual(rbw_cfg["ui_url"], "https://vault.bitwarden.eu")
        self.assertEqual(rbw_cfg["notifications_url"], "https://notifications.bitwarden.eu")
        self.assertEqual(rbw_cfg["pinentry"], str(self.bin / "pinentry-qt"))

        log = self.read_rbw_log()
        self.assertIn("stop-agent", log)
        self.assertIn("login", log)
        self.assertIn("unlock", log)
        self.assertIn("sync", log)
        self.assertIn("get --raw restic-home", log)

        conf = self.home / ".config" / "rclone" / "rclone.conf"
        self.assertEqual(stat.S_IMODE(conf.stat().st_mode), 0o600)
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "cid-from-field")
        self.assertEqual(gdrive["client_secret"], "csec-from-field")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//field-rt")
        self.assertIn(
            "PW=  pw with leading and trailing spaces  \n",
            self.capture.read_text(encoding="utf-8"),
        )

    def test_pty_rbw_headless_pinentry_curses_notes_crlf_and_custom_item(self):
        self.write_rbw_item(
            {
                "data": {"password": "pw-notes-crlf"},
                "fields": [{"name": "refresh_token", "value": "(未設定)"}],
                "notes": (
                    "client_id: \"cid-from-notes\"\r\n"
                    "  client_secret = 'csec-from-notes'\r\n"
                    "refresh_token: (not set)\r\n"
                    "token: <replace me>\r\n"
                    "- token: {\"refresh_token\":\"1//notes-tok\"}\r\n"
                ),
            }
        )
        env = self.rbw_env(
            RBW_ITEM="alt-backup-item",
            RBW_EXPECTED_ITEM="alt-backup-item",
            EXPECTED_RESTIC_PASSWORD="pw-notes-crlf",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//notes-tok",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-headless-notes",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'alt-backup-item' の設定・鍵を自動取得しますか？ [Y/n]", "y"),
                ("Bitwarden メールアドレス [Enter で mitac31709@gmail.com]:", "custom@example.org"),
            ],
        )
        self.assertEqual(consumed, 2, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)

        rbw_cfg = self.read_rbw_config()
        self.assertEqual(rbw_cfg["email"], "custom@example.org")
        self.assertEqual(rbw_cfg["pinentry"], str(self.bin / "pinentry-curses"))

        conf = self.home / ".config" / "rclone" / "rclone.conf"
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "cid-from-notes")
        self.assertEqual(gdrive["client_secret"], "csec-from-notes")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//notes-tok")

    def test_non_tty_preunlocked_rbw_restores_without_prompts(self):
        self.write_rbw_config(
            {
                "email": "mitac31709@gmail.com",
                "base_url": "https://api.bitwarden.eu",
                "pinentry": str(self.bin / "pinentry-curses"),
            }
        )
        (self.rbw_state / "unlocked").touch()
        self.write_rbw_item(
            {
                "data": {"password": "pw-preunlocked"},
                "notes": (
                    "  client_id: cid-pre\n"
                    "  client_secret: csec-pre\n"
                    "  refresh_token: 1//pre-rt\n"
                ),
            }
        )
        env = self.rbw_env(
            EXPECTED_RESTIC_PASSWORD="pw-preunlocked",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//pre-rt",
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-nontty-unlocked",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        self.assertIn("Bitwarden (restic-home) から gdrive: を自動設定しました。", result.stderr)

    def test_pty_readonly_hm_rbw_config_skips_config_set(self):
        store_cfg = self.root / "store-rbw-config.json"
        hm_cfg = {
            "email": "mitac31709@gmail.com",
            "base_url": "https://api.bitwarden.eu",
            "identity_url": "https://identity.bitwarden.eu",
            "ui_url": "https://vault.bitwarden.eu",
            "notifications_url": "https://notifications.bitwarden.eu",
            "pinentry": str(self.bin / "pinentry-qt"),
        }
        store_cfg.write_text(json.dumps(hm_cfg), encoding="utf-8")
        store_cfg.chmod(0o444)
        self.addCleanup(store_cfg.chmod, 0o600)
        hm_link = self.home / ".config" / "rbw" / "config.json"
        hm_link.parent.mkdir(parents=True)
        hm_link.symlink_to(store_cfg)

        self.write_rbw_config(hm_cfg)
        self.write_rbw_item(
            {
                "data": {"password": "pw-hm"},
                "notes": (
                    "client_id: cid-hm\n"
                    "client_secret: csec-hm\n"
                    "refresh_token: 1//hm-rt\n"
                ),
            }
        )
        env = self.rbw_env(
            DISPLAY=":0",
            EXPECTED_RESTIC_PASSWORD="pw-hm",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//hm-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-hm-ro",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", ""),
            ],
        )
        self.assertEqual(consumed, 1, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        log = self.read_rbw_log()
        self.assertFalse(any(line.startswith("config set ") for line in log), log)

    def test_pty_rbw_partial_item_prefills_and_oauth_reconnect(self):
        self.write_rbw_config(
            {
                "email": "mitac31709@gmail.com",
                "base_url": "https://api.bitwarden.eu",
                "pinentry": str(self.bin / "pinentry-qt"),
            }
        )
        self.write_rbw_item(
            {
                "data": {"password": "pw-partial"},
                "notes": (
                    "  client_id: cid-partial-123456\n"
                    "  client_secret: csec-partial\n"
                    "  refresh_token: (未設定)\n"
                ),
            }
        )
        oauth_token = json.dumps(
            {
                "access_token": "oauth-acc",
                "token_type": "Bearer",
                "refresh_token": "1//partial-reconnected",
                "expiry": "2031-01-01T00:00:00Z",
            }
        )
        env = self.rbw_env(
            DISPLAY=":0",
            EXPECTED_RESTIC_PASSWORD="pw-partial",
            SIMULATE_OAUTH_TOKEN=oauth_token,
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//partial-reconnected",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-partial",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", ""),
                ("[Enter で維持: cid-partial-...]:", ""),
                ("[Enter で既存値を維持]:", ""),
                ("Google OAuth refresh_token", ""),
            ],
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertNotIn("入力は非表示", output)
        conf = self.home / ".config" / "rclone" / "rclone.conf"
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "cid-partial-123456")
        self.assertEqual(gdrive["client_secret"], "csec-partial")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//partial-reconnected")

    def test_pty_rbw_login_failure_recovers_via_register(self):
        self.write_rbw_config(
            {
                "email": "mitac31709@gmail.com",
                "base_url": "https://api.bitwarden.eu",
                "pinentry": str(self.bin / "pinentry-qt"),
            }
        )
        self.write_rbw_item(
            {
                "data": {"password": "pw-reg"},
                "notes": (
                    "client_id: cid-reg\n"
                    "client_secret: csec-reg\n"
                    "refresh_token: 1//reg-rt\n"
                ),
            }
        )
        env = self.rbw_env(
            DISPLAY=":0",
            RBW_SHIM_NEED_REGISTER="1",
            EXPECTED_RESTIC_PASSWORD="pw-reg",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//reg-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-register-recover",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", ""),
                ("[r/l/m/q]:", "r"),
            ],
        )
        self.assertEqual(consumed, 2, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertIn("register", self.read_rbw_log())

    def test_pty_rbw_probe_failure_resync_in_place_preserves_new_rclone(self):
        restore_root = self.root / "restore-root"
        target_home = restore_root / "home" / "mitac"
        conf = target_home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.touch()
        conf.chmod(0o600)
        subprocess.run(
            [
                self.real_rclone,
                "config",
                "create",
                "gdrive",
                "drive",
                "client_id",
                "cid-stale",
                "client_secret",
                "csec-stale",
                "scope",
                "drive",
                "token",
                json.dumps(
                    {
                        "access_token": "x",
                        "token_type": "Bearer",
                        "refresh_token": "1//stale-rt",
                        "expiry": "2000-01-01T00:00:00Z",
                    }
                ),
                "config_refresh_token",
                "false",
                "config_is_local",
                "false",
            ],
            env=dict(self.environment, RCLONE_CONFIG=str(conf)),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )

        self.write_rbw_config(
            {
                "email": "mitac31709@gmail.com",
                "base_url": "https://api.bitwarden.eu",
                "pinentry": str(self.bin / "pinentry-qt"),
            }
        )
        self.write_rbw_item(
            {
                "data": {"password": "pw-before-sync"},
                "notes": (
                    "client_id: cid-stale\n"
                    "client_secret: csec-stale\n"
                    "refresh_token: 1//stale-rt\n"
                ),
            }
        )
        resync_item = self.write_rbw_item(
            {
                "data": {"password": "pw-after-sync"},
                "notes": (
                    "client_id: cid-resynced\n"
                    "client_secret: csec-resynced\n"
                    "refresh_token: 1//resynced-rt\n"
                ),
            },
            filename="item-resync.json",
        )
        # Simulate user previously unlocked agent before updating Bitwarden on another device.
        (self.rbw_state / "unlocked").touch()
        (self.rbw_state / "first-sync-done").touch()

        fixture = self.root / "fixture-stage"
        (fixture / "home" / "mitac" / ".config" / "rclone").mkdir(parents=True)
        (fixture / "home" / "mitac" / ".config" / "rclone" / "rclone.conf").write_text(
            "[gdrive]\ntype = drive\nclient_id = stale-from-snapshot\n", encoding="utf-8"
        )

        env = self.rbw_env(
            HOME=str(target_home),
            RESTORE_ROOT=str(restore_root),
            FIXTURE_STAGE_TREE=str(fixture),
            DISPLAY=":0",
            RBW_RESYNC_ITEM_FILE=str(resync_item),
            EXPECTED_RESTIC_PASSWORD="pw-after-sync",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//resynced-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-resync-inplace",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("[b/r/o/t/q]:", "b"),
            ],
        )
        self.assertEqual(consumed, 1, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        gdrive = self.dump_gdrive(conf)
        self.assertEqual(gdrive["client_id"], "cid-resynced")
        self.assertEqual(gdrive["client_secret"], "csec-resynced")
        self.assertEqual(json.loads(gdrive["token"])["refresh_token"], "1//resynced-rt")

    def test_pty_rbw_wrong_password_resync_recovers(self):
        self.write_rbw_config(
            {
                "email": "mitac31709@gmail.com",
                "base_url": "https://api.bitwarden.eu",
                "pinentry": str(self.bin / "pinentry-qt"),
            }
        )
        self.write_rbw_item(
            {
                "data": {"password": "old-wrong-password"},
                "notes": (
                    "client_id: cid-pw\n"
                    "client_secret: csec-pw\n"
                    "refresh_token: 1//pw-rt\n"
                ),
            }
        )
        resync_item = self.write_rbw_item(
            {
                "data": {"password": "updated-right-password"},
                "notes": (
                    "client_id: cid-pw\n"
                    "client_secret: csec-pw\n"
                    "refresh_token: 1//pw-rt\n"
                ),
            },
            filename="item-pw-resync.json",
        )
        env = self.rbw_env(
            DISPLAY=":0",
            RBW_RESYNC_ITEM_FILE=str(resync_item),
            EXPECTED_RESTIC_PASSWORD="updated-right-password",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//pw-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-pw-resync",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", ""),
                ("[b/m/q]:", "b"),
            ],
        )
        self.assertEqual(consumed, 2, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertIn("PW=updated-right-password\n", self.capture.read_text(encoding="utf-8"))

    def test_pty_rbw_empty_password_manual_fallback(self):
        self.write_rbw_config(
            {
                "email": "mitac31709@gmail.com",
                "base_url": "https://api.bitwarden.eu",
                "pinentry": str(self.bin / "pinentry-qt"),
            }
        )
        self.write_rbw_item(
            {
                "data": {"password": ""},
                "notes": (
                    "client_id: cid-epw\n"
                    "client_secret: csec-epw\n"
                    "refresh_token: 1//epw-rt\n"
                ),
            }
        )
        env = self.rbw_env(
            DISPLAY=":0",
            EXPECTED_RESTIC_PASSWORD="manual-fallback-password",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//epw-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-empty-pw-manual",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", ""),
                ("[b/m/q]:", "m"),
                ("restic 暗号化パスワードを入力してください", "manual-fallback-password"),
            ],
        )
        self.assertEqual(consumed, 3, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertIn(
            "PW=manual-fallback-password\n", self.capture.read_text(encoding="utf-8")
        )

    def test_pty_declining_rbw_falls_back_to_manual_without_reprompt(self):
        env = self.rbw_env(
            EXPECTED_RESTIC_PASSWORD="declined-manual-pw",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//declined-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "rbw-decline",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Bitwarden (rbw) から項目 'restic-home' の設定・鍵を自動取得しますか？ [Y/n]", "n"),
                ("Google OAuth client_id:", "cid-manual"),
                ("Google OAuth client_secret:", "csec-manual"),
                ("Google OAuth refresh_token", "1//declined-rt"),
                ("restic 暗号化パスワードを入力してください", "declined-manual-pw"),
            ],
        )
        self.assertEqual(consumed, 5, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertEqual(output.count("自動取得しますか？"), 1, output)
        log = self.read_rbw_log()
        self.assertNotIn("login", log)
        self.assertNotIn("unlock", log)

    def test_pty_missing_rbw_on_non_nix_host_falls_back_to_manual(self):
        (self.bin / "rbw").unlink()
        clean_dirs = [
            d
            for d in os.environ["PATH"].split(os.pathsep)
            if d and not (Path(d) / "rbw").exists() and not (Path(d) / "nix").exists()
        ]
        extra_bin = self.root / "non-nix-core-bin"
        extra_bin.mkdir(exist_ok=True)
        for tool in (
            "bash", "env", "dirname", "basename", "grep", "cat", "rm", "mv",
            "cp", "mkdir", "chmod", "stat", "df", "awk", "mktemp", "uname",
            "find", "jq", "python3", "tr", "sed", "touch", "head", "sort",
        ):
            resolved = shutil.which(tool)
            if resolved and not (extra_bin / tool).exists():
                (extra_bin / tool).symlink_to(resolved)
        env = self.rbw_env(
            PATH=f"{self.bin}:{extra_bin}:{os.pathsep.join(clean_dirs)}",
            EXPECTED_RESTIC_PASSWORD="no-rbw-manual-pw",
            SIMULATE_ABOUT_REQUIRE_TOKEN="1//no-rbw-rt",
        )
        rc, output, consumed = run_in_pty(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "no-rbw-fallback",
                str(SCRIPT),
                str(self.target),
            ],
            cwd=self.root,
            env=env,
            steps=[
                ("Google OAuth client_id:", "cid-norbw"),
                ("Google OAuth client_secret:", "csec-norbw"),
                ("Google OAuth refresh_token", "1//no-rbw-rt"),
                ("restic 暗号化パスワードを入力してください", "no-rbw-manual-pw"),
            ],
        )
        self.assertEqual(consumed, 4, output)
        self.assertEqual(rc, 0, output)
        self.assertIn(SUCCESS, output)
        self.assertNotIn("Bitwarden (rbw) から項目", output)

    def _run_move_tree_case(self, *, func_name, force_exdev="0", extra_env=None, case_id=""):
        suffix = f"{func_name}-{force_exdev}" + (f"-{case_id}" if case_id else "")
        src = self.root / f"move-src-{suffix}"
        dst = self.root / f"move-dst-{suffix}"
        outside = self.root / f"move-outside-{suffix}"
        src.mkdir()
        dst.mkdir()
        outside.mkdir()
        self.addCleanup(self.make_writable_tree, src)
        self.addCleanup(self.make_writable_tree, dst)

        # Unbacked destination files & protected active staging directory must survive.
        (dst / "keep.txt").write_bytes(b"keep-me\n")
        protected = dst / ".restore-mitac-KEEP"
        protected.mkdir()
        (protected / "sentinel.txt").write_bytes(b"active-stage\n")

        # Symlink in dst must be replaced by real directory without touching symlink target.
        (outside / "store.txt").write_bytes(b"from-outside\n")
        (dst / "linked-dir").symlink_to(outside)

        # Read-only nested directory in dst being replaced by a single file in src.
        old_dir = dst / "dir-becomes-file"
        (old_dir / "nested").mkdir(parents=True)
        (old_dir / "nested" / "old.txt").write_bytes(b"stale\n")
        (old_dir / "nested" / "old.txt").chmod(0o400)
        (old_dir / "nested").chmod(0o500)
        old_dir.chmod(0o500)

        # Populate src with challenging filesystem objects.
        (src / "linked-dir").mkdir()
        (src / "linked-dir" / "new.txt").write_bytes(b"real-dir-content\n")
        (src / "dir-becomes-file").write_bytes(b"replaced-with-file\n")

        (src / "space name.txt").write_bytes(b"spaces\n")
        (src / "-leading-hyphen.txt").write_bytes(b"hyphen\n")
        (src / "line1\nline2.txt").write_bytes(b"newline-name\n")

        (src / "zero-mode.bin").write_bytes(b"zero-mode-secret\n")
        (src / "zero-mode.bin").chmod(0o000)

        ro_dir = src / "ro-dir"
        ro_dir.mkdir()
        (ro_dir / "inner.txt").write_bytes(b"inner-secret\n")
        (ro_dir / "inner.txt").chmod(0o400)
        fixed_mtime = 1746100000
        os.utime(ro_dir, (fixed_mtime, fixed_mtime))
        ro_dir.chmod(0o500)

        if func_name != "move_tree_bash":
            noperm_dir = src / "noperm-dir"
            noperm_dir.mkdir()
            (noperm_dir / "hidden.txt").write_bytes(b"inside-000\n")
            os.utime(noperm_dir, (fixed_mtime, fixed_mtime))
            noperm_dir.chmod(0o000)

            (src / "hard_a").write_bytes(b"hardlink-payload\n")
            os.link(src / "hard_a", src / "hard_b")
            os.mkfifo(src / "pipe.fifo", 0o600)

        (src / "valid-link").symlink_to("space name.txt")
        (src / "dangling-link").symlink_to("/nonexistent/target/path")

        # Colliding entry inside src matching protect_path must NOT clobber protected dir.
        collide = src / ".restore-mitac-KEEP"
        collide.mkdir()
        (collide / "stale.txt").write_bytes(b"must-not-overwrite\n")

        env = dict(self.environment, _RESTORE_TEST_FORCE_EXDEV=force_exdev)
        if extra_env:
            env.update(extra_env)

        result = subprocess.run(
            [
                "bash",
                "-c",
                f'set -euo pipefail; source "$1"; {func_name} "$2" "$3" "$4"',
                "move-test",
                str(SCRIPT),
                str(src),
                str(dst),
                str(protected),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=30,
        )
        stderr_text = result.stderr.decode("utf-8", errors="replace")
        stdout_text = result.stdout.decode("utf-8", errors="replace")
        self.assertEqual(result.returncode, 0, stdout_text + stderr_text)
        self.assertIn("移動完了:", stderr_text)
        self.assertFalse(src.exists())

        self.assertEqual((dst / "keep.txt").read_bytes(), b"keep-me\n")
        self.assertEqual((protected / "sentinel.txt").read_bytes(), b"active-stage\n")
        self.assertFalse((protected / "stale.txt").exists())

        self.assertFalse((dst / "linked-dir").is_symlink())
        self.assertEqual((dst / "linked-dir" / "new.txt").read_bytes(), b"real-dir-content\n")
        self.assertEqual((outside / "store.txt").read_bytes(), b"from-outside\n")

        self.assertTrue((dst / "dir-becomes-file").is_file())
        self.assertEqual((dst / "dir-becomes-file").read_bytes(), b"replaced-with-file\n")

        self.assertEqual((dst / "space name.txt").read_bytes(), b"spaces\n")
        self.assertEqual((dst / "-leading-hyphen.txt").read_bytes(), b"hyphen\n")
        self.assertEqual((dst / "line1\nline2.txt").read_bytes(), b"newline-name\n")

        z = dst / "zero-mode.bin"
        self.assertEqual(stat.S_IMODE(z.stat().st_mode), 0o000)
        z.chmod(0o400)
        self.assertEqual(z.read_bytes(), b"zero-mode-secret\n")

        dst_ro = dst / "ro-dir"
        self.assertEqual(stat.S_IMODE(dst_ro.stat().st_mode), 0o500)
        self.assertEqual(int(dst_ro.stat().st_mtime), fixed_mtime)
        self.assertEqual((dst_ro / "inner.txt").read_bytes(), b"inner-secret\n")
        self.assertEqual(stat.S_IMODE((dst_ro / "inner.txt").stat().st_mode), 0o400)

        self.assertEqual(os.readlink(dst / "valid-link"), "space name.txt")
        self.assertEqual(os.readlink(dst / "dangling-link"), "/nonexistent/target/path")

        if func_name != "move_tree_bash":
            dst_noperm = dst / "noperm-dir"
            self.assertEqual(stat.S_IMODE(dst_noperm.stat().st_mode), 0o000)
            self.assertEqual(int(dst_noperm.stat().st_mtime), fixed_mtime)
            dst_noperm.chmod(0o700)
            self.assertEqual((dst_noperm / "hidden.txt").read_bytes(), b"inside-000\n")

            st_a = os.lstat(dst / "hard_a")
            st_b = os.lstat(dst / "hard_b")
            self.assertEqual(st_a.st_ino, st_b.st_ino)
            self.assertEqual(st_a.st_nlink, 2)
            self.assertEqual((dst / "hard_a").read_bytes(), b"hardlink-payload\n")
            self.assertEqual((dst / "hard_b").read_bytes(), b"hardlink-payload\n")

            st_fifo = os.lstat(dst / "pipe.fifo")
            self.assertTrue(stat.S_ISFIFO(st_fifo.st_mode))

    def test_move_tree_native_same_fs_cross_fs_and_c_locale(self):
        for force_exdev in ("0", "1"):
            with self.subTest(force_exdev=force_exdev):
                self._run_move_tree_case(
                    func_name="move_tree_native",
                    force_exdev=force_exdev,
                )
        with self.subTest(locale="C"):
            self._run_move_tree_case(
                func_name="move_tree_native",
                force_exdev="0",
                case_id="c-locale",
                extra_env={
                    "LC_ALL": "C",
                    "LANG": "C",
                },
            )

    def test_move_tree_bash_fallback_edge_cases(self):
        self._run_move_tree_case(func_name="move_tree_bash")

    def test_move_tree_python_large_batch_fast_and_reports_counts(self):
        src = self.root / "bulk-src"
        dst = self.root / "bulk-dst"
        src.mkdir()
        dst.mkdir()
        for d in range(100):
            sub = src / f"dir-{d:03d}"
            sub.mkdir()
            for f in range(20):
                (sub / f"file-{f:02d}.dat").write_bytes(b"x")

        start = time.monotonic()
        result = subprocess.run(
            [
                "bash",
                "-c",
                'set -euo pipefail; source "$1"; move_tree "$2" "$3"',
                "move-bulk",
                str(SCRIPT),
                str(src),
                str(dst),
            ],
            cwd=self.root,
            env=self.environment,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        elapsed = time.monotonic() - start
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertLess(elapsed, 5.0)
        self.assertIn("移動完了: ファイル 2000 件・ディレクトリ 101 件", result.stderr)
        self.assertFalse(src.exists())
        self.assertEqual((dst / "dir-099" / "file-19.dat").read_bytes(), b"x")

    def test_in_place_auto_stages_inside_target_home_on_separate_fs(self):
        restore_root = self.root / "auto-fs-root"
        target_home = restore_root / "home" / "mitac"
        (target_home / "MySettings").mkdir(parents=True)
        (target_home / "MySettings" / "old.txt").write_text("old\n", encoding="utf-8")
        (target_home / "unbacked.txt").write_text("keep-me\n", encoding="utf-8")

        conf = target_home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")
        conf.chmod(0o600)

        fixture = self.root / "auto-fs-fixture"
        (fixture / "home" / "mitac" / "MySettings").mkdir(parents=True)
        (fixture / "home" / "mitac" / "MySettings" / "old.txt").write_text(
            "restored\n", encoding="utf-8"
        )
        (fixture / "home" / "mitac" / ".config" / "rclone").mkdir(parents=True)
        (fixture / "home" / "mitac" / ".config" / "rclone" / "rclone.conf").write_text(
            "[gdrive]\ntype = local\n", encoding="utf-8"
        )

        # Simulate /home/mitac sitting on a separate filesystem/Btrfs subvolume (@home vs @).
        real_stat = shutil.which("stat")
        self.assertIsNotNone(real_stat)
        fs_bin = self.root / "fs-bin"
        fs_bin.mkdir()
        stat_shim = fs_bin / "stat"
        stat_shim.write_text(
            '#!/usr/bin/env bash\n'
            'if [[ ${1:-} == -Lc && ${2:-} == %d && ${3:-} == -- && ${4:-} == "$SIMULATED_SEPARATE_HOME" ]]; then\n'
            '  printf "999999\\n"\n'
            '  exit 0\n'
            'fi\n'
            'exec "$REAL_STAT" "$@"\n',
            encoding="utf-8",
        )
        stat_shim.chmod(0o700)

        env = {k: v for k, v in self.environment.items() if k != "RESTORE_STAGE_PARENT"}
        env.update(
            HOME=str(target_home),
            PATH=f"{fs_bin}:{self.environment['PATH']}",
            RESTORE_ROOT=str(restore_root),
            _RESTORE_DEFAULT_STAGE_PARENT=str(self.stage_parent),
            FIXTURE_STAGE_TREE=str(fixture),
            RESTIC_PASSWORD="correct-pw",
            REAL_STAT=real_stat,
            SIMULATED_SEPARATE_HOME=str(target_home),
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "auto-stage-home",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        self.assertIn(f"一時展開先に {target_home} を選択しました", result.stderr)
        self.assertIn("別ファイルシステム／サブボリューム", result.stderr)
        self.assertIn("展開・検証が完了しました。", result.stderr)
        self.assertIn("移動完了:", result.stderr)

        captured = self.capture.read_text(encoding="utf-8")
        stage_line = next(
            line for line in captured.splitlines() if line.startswith("STAGE_DIR=")
        )
        stage_dir = Path(stage_line.split("=", 1)[1])
        self.assertEqual(stage_dir.parent, target_home)
        self.assertTrue(stage_dir.name.startswith(".restore-mitac-"))

        # Staging dir must be cleaned up and restored/unbacked files must match.
        self.assertFalse(list(target_home.glob(".restore-mitac-*")))
        self.assertEqual(
            (target_home / "MySettings" / "old.txt").read_text(encoding="utf-8"),
            "restored\n",
        )
        self.assertEqual(
            (target_home / "unbacked.txt").read_text(encoding="utf-8"),
            "keep-me\n",
        )

    def test_in_place_auto_stages_in_default_parent_when_same_fs(self):
        restore_root = self.root / "same-fs-root"
        target_home = restore_root / "home" / "mitac"
        (target_home / "MySettings").mkdir(parents=True)
        conf = target_home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")
        conf.chmod(0o600)

        fixture = self.root / "same-fs-fixture"
        (fixture / "home" / "mitac" / "MySettings").mkdir(parents=True)
        (fixture / "home" / "mitac" / "MySettings" / "new.txt").write_text(
            "same-fs-ok\n", encoding="utf-8"
        )
        (fixture / "home" / "mitac" / ".config" / "rclone").mkdir(parents=True)
        (fixture / "home" / "mitac" / ".config" / "rclone" / "rclone.conf").write_text(
            "[gdrive]\ntype = local\n", encoding="utf-8"
        )

        env = {k: v for k, v in self.environment.items() if k != "RESTORE_STAGE_PARENT"}
        env.update(
            HOME=str(target_home),
            RESTORE_ROOT=str(restore_root),
            _RESTORE_DEFAULT_STAGE_PARENT=str(self.stage_parent),
            FIXTURE_STAGE_TREE=str(fixture),
            RESTIC_PASSWORD="correct-pw",
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "auto-stage-same-fs",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        captured = self.capture.read_text(encoding="utf-8")
        stage_line = next(
            line for line in captured.splitlines() if line.startswith("STAGE_DIR=")
        )
        stage_dir = Path(stage_line.split("=", 1)[1])
        self.assertEqual(stage_dir.parent, self.stage_parent)
        self.assertTrue(stage_dir.name.startswith("restore-mitac-"))
        self.assertEqual(list(self.stage_parent.iterdir()), [])
        self.assertEqual(
            (target_home / "MySettings" / "new.txt").read_text(encoding="utf-8"),
            "same-fs-ok\n",
        )

    def test_ensure_tools_requests_unzip_when_helper_missing(self):
        fake_bin = self.root / "nix-only-bin"
        fake_bin.mkdir()
        # Provide coreutils/bash/restic/rclone/jq, plus nix, WITHOUT restore-helper/unzip/rbw.
        for tool in ("bash", "dirname", "basename", "grep", "cat", "rm"):
            resolved = shutil.which(tool)
            self.assertIsNotNone(resolved)
            (fake_bin / tool).symlink_to(resolved)
        for tool in ("rclone", "restic", "jq"):
            (fake_bin / tool).write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            (fake_bin / tool).chmod(0o700)

        nix_args_file = self.root / "nix-args.txt"
        nix_shim = fake_bin / "nix"
        nix_shim.write_text(
            '#!/usr/bin/env bash\n'
            'printf "%s\\n" "$@" > "$NIX_ARGS_FILE"\n'
            'exit 0\n',
            encoding="utf-8",
        )
        nix_shim.chmod(0o700)

        conf = self.home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")

        env = dict(
            self.environment,
            PATH=str(fake_bin),
            RESTORE_HELPER_BIN="",
            RESTIC_PASSWORD="pw",
            NIX_ARGS_FILE=str(nix_args_file),
        )
        result = subprocess.run(
            [
                str(fake_bin / "bash"),
                "-c",
                'source "$1"; ensure_tools',
                "ensure-tools-test",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        args = nix_args_file.read_text(encoding="utf-8").splitlines()
        self.assertIn("nixpkgs#unzip", args)
        self.assertTrue(any("unzip" in line for line in args), args)

    def test_ensure_tools_forwards_flags_and_checks_sqlite3_for_new_device(self):
        fake_bin = self.root / "minimal-sqlite-bin"
        fake_bin.mkdir()
        for tool in ("bash", "dirname", "basename", "grep", "cat", "rm"):
            resolved = shutil.which(tool)
            self.assertIsNotNone(resolved)
            (fake_bin / tool).symlink_to(resolved)
        for tool in ("rclone", "restic", "jq", "unzip"):
            (fake_bin / tool).write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            (fake_bin / tool).chmod(0o700)

        nix_args_file = self.root / "nix-args-flags.txt"
        nix_shim = fake_bin / "nix"
        nix_shim.write_text(
            '#!/usr/bin/env bash\n'
            'printf "%s\\n" "$@" > "$NIX_ARGS_FILE"\n'
            'exit 0\n',
            encoding="utf-8",
        )
        nix_shim.chmod(0o700)

        conf = self.home / ".config" / "rclone" / "rclone.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("[gdrive]\ntype = local\n", encoding="utf-8")

        env = dict(
            self.environment,
            PATH=str(fake_bin),
            RESTORE_HELPER_BIN="",
            RESTIC_PASSWORD="pw",
            NIX_ARGS_FILE=str(nix_args_file),
        )
        result = subprocess.run(
            [
                str(fake_bin / "bash"),
                "-c",
                'source "$1"; parse_args --from vaio --new-device /tmp/out; ensure_tools --from vaio --new-device /tmp/out',
                "ensure-tools-flags-test",
                str(SCRIPT),
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        args = nix_args_file.read_text(encoding="utf-8").splitlines()
        self.assertIn("nixpkgs#sqlite", args)
        self.assertIn("--from", args)
        self.assertIn("vaio", args)
        self.assertIn("--new-device", args)
        self.assertIn("/tmp/out", args)


class RestoreSystemStateTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="restore-sys-state-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.sudo_log = self.root / "sudo.log"

        write_sudo_shim(self.bin, allow_service_reloads=True)
        systemctl_shim = self.bin / "systemctl"
        systemctl_shim.write_text(
            '#!/usr/bin/env bash\n'
            'if [[ ${1:-} == is-active && ${2:-} == --quiet ]]; then\n'
            '  case ${3:-} in\n'
            '    NetworkManager.service|bluetooth.service|tailscaled.service) exit 0 ;;\n'
            '    *) exit 1 ;;\n'
            '  esac\n'
            'fi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        systemctl_shim.chmod(0o700)
        nmcli_shim = self.bin / "nmcli"
        nmcli_shim.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        nmcli_shim.chmod(0o700)

        self.stage_sys = self.root / "stage-sys"
        (self.stage_sys / "nm-connections").mkdir(parents=True)
        (self.stage_sys / "nm-connections" / "wifi.nmconnection").write_text(
            "[connection]\n", encoding="utf-8"
        )
        (self.stage_sys / "bluetooth" / "AA:BB").mkdir(parents=True)
        (self.stage_sys / "bluetooth" / "AA:BB" / "info").write_text(
            "[General]\n", encoding="utf-8"
        )
        (self.stage_sys / "cloudflare-warp").mkdir(parents=True)
        (self.stage_sys / "cloudflare-warp" / "reg.json").write_text(
            "{}\n", encoding="utf-8"
        )
        (self.stage_sys / "tailscale").mkdir(parents=True)
        (self.stage_sys / "tailscale" / "tailscaled.state").write_text(
            "ts\n", encoding="utf-8"
        )

    def run_restore_system_state(self, root_prefix: str) -> list[str]:
        if self.sudo_log.exists():
            self.sudo_log.unlink()
        env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            SUDO_LOG=str(self.sudo_log),
        )
        result = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; run_sudo() { sudo "$@"; }; restore_system_state "$2" "$3"',
                "restore-system-state-test",
                str(SCRIPT),
                str(self.stage_sys),
                root_prefix,
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return self.sudo_log.read_text(encoding="utf-8").splitlines()

    def test_non_root_prefix_skips_live_host_service_reloads(self):
        alt_root = self.root / "alt-root"
        calls = self.run_restore_system_state(str(alt_root))
        self.assertTrue(any(f"chown -R root:root -- {alt_root}/var/lib/bluetooth" == c for c in calls))
        self.assertTrue(any(f"chown -R root:root -- {alt_root}/var/lib/cloudflare-warp" == c for c in calls))
        self.assertFalse(any("NetworkManager" in c or "tailscale" in c for c in calls), calls)
        self.assertFalse((alt_root / "etc" / "NetworkManager" / "system-connections").exists())
        self.assertFalse((alt_root / "var" / "lib" / "tailscale").exists())
        self.assertFalse(any(c.startswith(("systemctl ", "nmcli ")) for c in calls), calls)

    def test_live_root_reloads_only_active_units(self):
        calls = self.run_restore_system_state("")
        self.assertIn("chown -R root:root -- /var/lib/bluetooth", calls)
        self.assertIn("chown -R root:root -- /var/lib/cloudflare-warp", calls)
        self.assertFalse(any("NetworkManager" in c or "tailscale" in c for c in calls), calls)
        if Path("/run/systemd/system").is_dir():
            self.assertNotIn("nmcli connection reload", calls)
            self.assertIn("systemctl restart bluetooth.service", calls)
            self.assertNotIn("systemctl restart tailscaled.service", calls)
            self.assertNotIn("systemctl restart cloudflare-warp.service", calls)
        else:
            self.assertFalse(any(c.startswith(("systemctl ", "nmcli ")) for c in calls), calls)


SECRETS_TOOL = Path(__file__).resolve().with_name("secrets-tool.sh")
AGENIX_RULES_SRC = Path(__file__).resolve().parent.parent / "secrets" / "agenix-rules.nix"


class AgenixRestoreAndSecretsTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="agenix-restore-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.home = self.root / "home"
        self.home.mkdir()
        self.rbw_state = self.root / "rbw-state"
        (self.rbw_state / "items").mkdir(parents=True)
        self.sudo_log = self.root / "sudo.log"
        self.restore_root = self.root / "restore-root"
        self.restore_root.mkdir()
        self.secrets_host_root = self.root / "secrets-host-root"
        self.secrets_host_root.mkdir()

        self.write_sudo_install_shim()
        self.write_multi_item_rbw_shim()
        for pin_name in ("pinentry-qt", "pinentry-curses"):
            pin = self.bin / pin_name
            pin.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            pin.chmod(0o700)

    def write_sudo_install_shim(self):
        shim = self.bin / "sudo"
        shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'if [[ -n ${SUDO_LOG:-} ]]; then\n'
            '  printf "%s\\n" "$*" >> "$SUDO_LOG"\n'
            'fi\n'
            'cmd=${1:-}\n'
            'shift || true\n'
            'case "$cmd" in\n'
            '  mkdir|chmod|cp|test|cat|find|python3|nm-agenix|*/nm-agenix)\n'
            '    exec "$cmd" "$@"\n'
            '    ;;\n'
            '  chown)\n'
            '    exit 0\n'
            '    ;;\n'
            '  install)\n'
            '    args=()\n'
            '    while (( $# > 0 )); do\n'
            '      case "$1" in\n'
            '        -o|-g) shift 2 ;;\n'
            '        *) args+=("$1"); shift ;;\n'
            '      esac\n'
            '    done\n'
            '    exec install "${args[@]}"\n'
            '    ;;\n'
            '  *)\n'
            '    exit 0\n'
            '    ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        shim.chmod(0o700)

    def write_multi_item_rbw_shim(self):
        rbw = self.bin / "rbw"
        rbw.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'state=${RBW_STATE_DIR:?}\n'
            'mkdir -p "$state/items"\n'
            'conf="$state/config.json"\n'
            '[[ -f $conf ]] || printf "{}" > "$conf"\n'
            'cmd=${1:-}\n'
            'shift || true\n'
            'case "$cmd" in\n'
            '  config)\n'
            '    sub=${1:-}; shift || true\n'
            '    case "$sub" in\n'
            '      show) cat "$conf" ;;\n'
            '      set)\n'
            '        tmp=$(mktemp "$state/cfg.XXXXXX")\n'
            '        jq --arg k "${1:-}" --arg v "${2:-}" \'.[$k] = $v\' "$conf" > "$tmp"\n'
            '        mv -f "$tmp" "$conf"\n'
            '        ;;\n'
            '      *) exit 1 ;;\n'
            '    esac\n'
            '    ;;\n'
            '  stop-agent|login) exit 0 ;;\n'
            '  unlocked) [[ -f "$state/unlocked" ]] ;;\n'
            '  unlock) touch "$state/unlocked" ;;\n'
            '  sync) exit 0 ;;\n'
            '  add)\n'
            '    item=${1:?}\n'
            '    [[ -f "$state/unlocked" ]] || exit 1\n'
            '    tmp=$(mktemp "$state/add.XXXXXX")\n'
            '    "${VISUAL:-${EDITOR:-cat}}" "$tmp"\n'
            '    pw=$(head -n1 "$tmp")\n'
            '    notes=$(tail -n +2 "$tmp")\n'
            '    jq -n --arg pw "$pw" --arg notes "$notes" \'{data: {password: $pw}, notes: $notes}\' > "$state/items/${item}.json"\n'
            '    rm -f -- "$tmp"\n'
            '    ;;\n'
            '  get)\n'
            '    raw=0\n'
            '    if [[ ${1:-} == --raw ]]; then raw=1; shift; fi\n'
            '    item=${1:-}\n'
            '    [[ -f "$state/unlocked" ]] || { printf "rbw get: locked\\n" >&2; exit 1; }\n'
            '    f="$state/items/${item}.json"\n'
            '    [[ -f $f ]] || { printf "rbw get: not found: %s\\n" "$item" >&2; exit 1; }\n'
            '    if (( raw == 1 )); then cat "$f"; else jq -r \'.data.password // empty\' "$f"; fi\n'
            '    ;;\n'
            '  *)\n'
            '    printf "unexpected rbw command: %s\\n" "$cmd" >&2\n'
            '    exit 1\n'
            '    ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        rbw.chmod(0o700)

    def write_rbw_item(self, name: str, data: dict):
        (self.rbw_state / "items" / f"{name}.json").write_text(json.dumps(data), encoding="utf-8")

    def write_rbw_config(self, cfg: dict | None = None):
        (self.rbw_state / "config.json").write_text(
            json.dumps(
                cfg
                or {
                    "email": "mitac31709@gmail.com",
                    "base_url": "https://api.bitwarden.eu",
                    "pinentry": str(self.bin / "pinentry-curses"),
                }
            ),
            encoding="utf-8",
        )

    def base_env(self, **extra) -> dict:
        env = os.environ.copy()
        env.update(
            {
                "HOME": str(self.home),
                "XDG_CONFIG_HOME": str(self.home / ".config"),
                "XDG_CACHE_HOME": str(self.home / ".cache"),
                "XDG_RUNTIME_DIR": str(self.root / "runtime"),
                "PATH": f"{self.bin}:{os.environ['PATH']}",
                "RBW_STATE_DIR": str(self.rbw_state),
                "SUDO_LOG": str(self.sudo_log),
                "RESTORE_ROOT": str(self.restore_root),
                "SECRETS_HOST_ROOT": str(self.secrets_host_root),
                "HOST_ARCH_FAKE": "",
            }
        )
        Path(env["XDG_RUNTIME_DIR"]).mkdir(parents=True, exist_ok=True)
        env.update(extra)
        return env

    def run_restore(self, args: list[str], env: dict) -> subprocess.CompletedProcess:
        return subprocess.run(
            [
                "bash",
                "-c",
                'source "$1"; check_platform() { :; }; shift; main "$@"',
                "agenix-restore-test",
                str(SCRIPT),
                *args,
            ],
            cwd=self.root,
            env=env,
            stdin=subprocess.DEVNULL,
            text=True,
            capture_output=True,
            timeout=20,
        )

    def test_agenix_only_restores_age_key_without_restic_or_rclone(self):
        for forbidden in ("restic", "rclone"):
            stub = self.bin / forbidden
            stub.write_text(
                f'#!/usr/bin/env bash\nprintf "{forbidden} should not run\\n" >&2\nexit 99\n',
                encoding="utf-8",
            )
            stub.chmod(0o700)

        self.write_rbw_config()
        (self.rbw_state / "unlocked").touch()
        secret_key = "AGE-SECRET-KEY-1QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ"
        self.write_rbw_item("agenix-master-key", {"data": {"password": secret_key}, "notes": ""})

        res = self.run_restore(["--agenix-only"], self.base_env())
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        key_dest = self.restore_root / "etc" / "agenix" / "master.key"
        self.assertTrue(key_dest.is_file())
        self.assertEqual(key_dest.read_text(encoding="utf-8"), secret_key + "\n")
        self.assertEqual(stat.S_IMODE(key_dest.stat().st_mode), 0o400)
        self.assertEqual(stat.S_IMODE(key_dest.parent.stat().st_mode), 0o700)
        self.assertNotIn(secret_key, res.stdout + res.stderr)
        self.assertTrue(any(f"chown root:root -- {key_dest}" == line for line in self.sudo_log.read_text(encoding="utf-8").splitlines()))

    def test_agenix_only_openssh_notes_and_rejects_extract_dir_and_bad_key(self):
        self.write_rbw_config()
        (self.rbw_state / "unlocked").touch()

        bad = self.run_restore(["--agenix-only", str(self.root / "extract")], self.base_env())
        self.assertNotEqual(bad.returncode, 0)

        self.write_rbw_item("agenix-master-key", {"data": {"password": "not-a-valid-key"}, "notes": ""})
        bad_key = self.run_restore(["--agenix-only"], self.base_env())
        self.assertNotEqual(bad_key.returncode, 0)
        self.assertFalse((self.restore_root / "etc" / "agenix" / "master.key").exists())

        openssh = (
            "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            "b3BlbnNzaC1rZXktdjEAAAAABG5vbmU=\n"
            "-----END OPENSSH PRIVATE KEY-----"
        )
        self.write_rbw_item("agenix-master-key", {"data": {"password": ""}, "notes": f"comment\n{openssh}\n"})
        ok = self.run_restore(["--agenix-only"], self.base_env())
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        key_dest = self.restore_root / "etc" / "agenix" / "master.key"
        self.assertEqual(key_dest.read_text(encoding="utf-8").strip(), openssh)
        self.assertEqual(stat.S_IMODE(key_dest.stat().st_mode), 0o400)

    def test_normal_restore_with_rbw_bootstraps_agenix_master_key_when_present(self):
        real_rclone = shutil.which("rclone")
        if not real_rclone:
            self.skipTest("rclone is required for normal restore integration")

        rclone_shim = self.bin / "rclone"
        rclone_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'if [[ ${1:-} == about && ${2:-} == gdrive: ]]; then\n'
            '  printf "Total: 100 GiB\\n"; exit 0\n'
            'fi\n'
            'exec "$REAL_RCLONE" "$@"\n',
            encoding="utf-8",
        )
        rclone_shim.chmod(0o700)

        stage_tree = self.root / "fixture-stage"
        (stage_tree / "home" / "mitac").mkdir(parents=True)
        (stage_tree / "home" / "mitac" / ".bashrc").write_text("# restored\n", encoding="utf-8")

        restic_shim = self.bin / "restic"
        fake_snap_id = "a" * 64
        restic_shim.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            'case "${1:-}" in\n'
            f'  snapshots) printf \'[{{"id":"{fake_snap_id}"}}]\\n\' ;;\n'
            '  stats) printf \'{"total_size":1024}\\n\' ;;\n'
            '  restore) cp -a -- "${FIXTURE_STAGE_TREE}/." "$4/" ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        restic_shim.chmod(0o700)

        self.write_rbw_config()
        (self.rbw_state / "unlocked").touch()
        self.write_rbw_item(
            "restic-home",
            {
                "data": {"password": "pw-normal-restore"},
                "notes": "client_id: cid\nclient_secret: csec\nrefresh_token: 1//rt\n",
            },
        )
        secret_key = "AGE-SECRET-KEY-1QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ"
        self.write_rbw_item("agenix-master-key", {"data": {"password": secret_key}, "notes": ""})

        stage_parent = self.root / "stage-parent"
        stage_parent.mkdir(exist_ok=True)
        env = self.base_env(
            REAL_RCLONE=real_rclone,
            FIXTURE_STAGE_TREE=str(stage_tree),
            RESTORE_STAGE_PARENT=str(stage_parent),
        )
        res = self.run_restore(["--from", "vaio", "--new-device"], env)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn(SUCCESS, res.stdout)
        self.assertEqual(
            (self.restore_root / "home" / "mitac" / ".bashrc").read_text(encoding="utf-8"),
            "# restored\n",
        )
        key_dest = self.restore_root / "etc" / "agenix" / "master.key"
        self.assertEqual(key_dest.read_text(encoding="utf-8"), secret_key + "\n")
        self.assertEqual(stat.S_IMODE(key_dest.stat().st_mode), 0o400)

        # Removing agenix-master-key must not fail normal restore.
        key_dest.unlink()
        (self.rbw_state / "items" / "agenix-master-key.json").unlink()
        res2 = self.run_restore(["--from", "vaio", "--new-device"], env)
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        self.assertFalse(key_dest.exists())

    @unittest.skipUnless(
        shutil.which("age") and shutil.which("age-keygen") and shutil.which("nix-instantiate"),
        "requires age, age-keygen, and nix-instantiate on PATH",
    )
    def test_secrets_tool_end_to_end_init_import_check_and_bootstrap(self):
        repo = self.root / "repo"
        (repo / "secrets").mkdir(parents=True)
        (repo / "scripts").mkdir(parents=True)
        (repo / "flake.nix").write_text("{ outputs = { ... }: {}; }\n", encoding="utf-8")
        shutil.copy2(AGENIX_RULES_SRC, repo / "secrets" / "agenix-rules.nix")
        (repo / "secrets" / "master-pubkey.txt").write_text("# empty placeholder\n", encoding="utf-8")

        self.write_rbw_config()
        (self.rbw_state / "unlocked").touch()
        restic_pw = "super-secret-restic-passphrase-42"
        self.write_rbw_item("restic-home", {"data": {"password": restic_pw}, "notes": ""})

        rclone_cfg = self.home / ".config" / "rclone" / "rclone.conf"
        rclone_cfg.parent.mkdir(parents=True, exist_ok=True)
        rclone_content = "[gdrive]\ntype = drive\nscope = drive\ntoken = {\"access_token\":\"secret-tok\"}\n"
        rclone_cfg.write_text(rclone_content, encoding="utf-8")

        ssh_dir = self.home / ".ssh"
        ssh_dir.mkdir(parents=True, exist_ok=True)
        ssh_priv_content = "-----BEGIN OPENSSH PRIVATE KEY-----\nfake-builder-key\n-----END OPENSSH PRIVATE KEY-----\n"
        ssh_pub_content = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestBuilderKey mitac@builder\n"
        (ssh_dir / "id_wsl_builder").write_text(ssh_priv_content, encoding="utf-8")
        (ssh_dir / "id_wsl_builder.pub").write_text(ssh_pub_content, encoding="utf-8")

        wol_cfg = self.home / ".config" / "wol-pc" / "config.env"
        wol_cfg.parent.mkdir(parents=True, exist_ok=True)
        wol_content = 'WOL_RELAY_HOST="raspberrypi"\nSSH_USER="mitac"\nSSH_PASSWORD="fake-wol-password"\n'
        wol_cfg.write_text(wol_content, encoding="utf-8")

        adb_dir = self.home / ".android"
        adb_dir.mkdir(parents=True, exist_ok=True)
        adb_priv_content = "-----BEGIN PRIVATE KEY-----\nfake-adb-key\n-----END PRIVATE KEY-----\n"
        adb_pub_content = "QAAAtestAdbPubKey mitac@test\n"
        (adb_dir / "adbkey").write_text(adb_priv_content, encoding="utf-8")
        (adb_dir / "adbkey.pub").write_text(adb_pub_content, encoding="utf-8")

        opencode_cfg = self.home / ".config" / "opencode" / "service.json"
        opencode_cfg.parent.mkdir(parents=True, exist_ok=True)
        opencode_content = '{"password":"fake-opencode-password"}\n'
        opencode_cfg.write_text(opencode_content, encoding="utf-8")

        nm_dir = self.root / "fake-nm-connections"
        nm_dir.mkdir(parents=True, exist_ok=True)
        (nm_dir / "TestWiFi.nmconnection").write_text(
            "[connection]\nid=TestWiFi\nuuid=1111-2222\ntype=wifi\ninterface-name=wlp0s20f3\ntimestamp=12345\n\n"
            "[wifi]\nssid=TestSSID\nmac-address=00:11:22:33:44:55\n\n"
            "[wifi-security]\nkey-mgmt=wpa-psk\npsk=fake-wifi-psk\n",
            encoding="utf-8",
        )

        gh_token = "gho_fakeSecretGitHubToken12345"
        gh_shim = self.bin / "gh"
        gh_shim.write_text(
            '#!/usr/bin/env bash\n'
            'case "$1 ${2:-}" in\n'
            '  "auth token") printf "%s\\n" "$FAKE_GH_TOKEN" ;;\n'
            '  "auth status") printf "Logged in to github.com account mitac-test (keyring)\\n" ;;\n'
            '  *) exit 1 ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        gh_shim.chmod(0o700)

        extra_env = {"FAKE_GH_TOKEN": gh_token}
        if os.environ.get("NM_AGENIX_BIN"):
            extra_env["NM_AGENIX_BIN"] = os.environ["NM_AGENIX_BIN"]
        env = self.base_env(**extra_env)

        def run_secrets(*args, stdin_text=None):
            return subprocess.run(
                ["bash", str(SECRETS_TOOL), str(repo), *args],
                cwd=repo,
                env=env,
                input=stdin_text if stdin_text is not None else "",
                text=True,
                capture_output=True,
                timeout=30,
            )

        res_init = run_secrets("init")
        self.assertEqual(res_init.returncode, 0, res_init.stdout + res_init.stderr)
        self.assertNotIn("AGE-SECRET-KEY-1", res_init.stdout + res_init.stderr)

        host_key = self.secrets_host_root / "etc" / "agenix" / "master.key"
        self.assertTrue(host_key.is_file())
        self.assertEqual(stat.S_IMODE(host_key.stat().st_mode), 0o400)
        master_key_txt = host_key.read_text(encoding="utf-8").strip()
        self.assertTrue(master_key_txt.startswith("AGE-SECRET-KEY-1"))

        rules_eval = subprocess.check_output(
            ["nix-instantiate", "--json", "--eval", "--strict", str(repo / "secrets" / "agenix-rules.nix")],
            env=env,
            text=True,
        )
        rules_obj = json.loads(rules_eval)
        pubkeys = rules_obj["restic-home-password.age"]["publicKeys"]
        self.assertEqual(len(pubkeys), 1)
        self.assertTrue(pubkeys[0].startswith("age1"))

        ts_key = "tskey-auth-fakeSecretTailscaleKey-999"
        for step_args, stdin_text in [
            (["import-restic"], None),
            (["import-rclone"], None),
            (["import-ssh"], None),
            (["import-gh"], None),
            (["import-wol"], None),
            (["import-adb"], None),
            (["import-opencode"], None),
            (["set-tailscale-key"], ts_key + "\n"),
            (["sync-wifi", "--nm-dir", str(nm_dir), "--lock-file", str(self.root / "sync.lock")], None),
        ]:
            r = run_secrets(*step_args, stdin_text=stdin_text)
            self.assertEqual(r.returncode, 0, f"{step_args}: {r.stdout}\n{r.stderr}")
            for leak in (
                restic_pw,
                "secret-tok",
                "fake-builder-key",
                gh_token,
                ts_key,
                "fake-wol-password",
                "fake-adb-key",
                "fake-opencode-password",
                "fake-wifi-psk",
                master_key_txt,
            ):
                self.assertNotIn(leak, r.stdout + r.stderr)

        check_res = run_secrets("check", "--decrypt")
        self.assertEqual(check_res.returncode, 0, check_res.stdout + check_res.stderr)
        self.assertIn(f"作成済み 9/{len(rules_obj)} 件", check_res.stdout)

        status_res = run_secrets("status")
        self.assertEqual(status_res.returncode, 0, status_res.stdout + status_res.stderr)
        self.assertIn("[あり]", status_res.stdout)

        expected_plaintexts = {
            "restic-home-password.age": (restic_pw, None),
            "rclone-conf.age": (rclone_content, "secret-tok"),
            "id-wsl-builder.age": (ssh_priv_content, "fake-builder-key"),
            "gh-hosts.yml.age": (
                f"github.com:\n    git_protocol: https\n    user: mitac-test\n    oauth_token: {gh_token}\n    users:\n        mitac-test:\n",
                gh_token,
            ),
            "wol-pc-env.age": (wol_content, "fake-wol-password"),
            "adbkey.age": (adb_priv_content, "fake-adb-key"),
            "opencode-service.json.age": (opencode_content, "fake-opencode-password"),
            "tailscale-authkey.age": (ts_key, ts_key),
        }
        for filename, (expected_plain, forbidden_cipher) in expected_plaintexts.items():
            age_path = repo / "secrets" / filename
            cipher_bytes = age_path.read_bytes()
            if forbidden_cipher:
                self.assertNotIn(forbidden_cipher.encode(), cipher_bytes)
            decrypted = subprocess.check_output(
                ["age", "--decrypt", "-i", str(host_key), str(age_path)],
                env=env,
                text=True,
            )
            self.assertEqual(decrypted, expected_plain)

        nm_plain = subprocess.check_output(
            ["age", "--decrypt", "-i", str(host_key), str(repo / "secrets" / "nm-connections.age")],
            env=env,
            text=True,
        )
        self.assertIn("TestSSID", nm_plain)
        self.assertNotIn("interface-name=", nm_plain)
        self.assertNotIn("mac-address=", nm_plain)

        self.assertEqual(
            (repo / "secrets" / "id-wsl-builder.pub").read_text(encoding="utf-8"),
            ssh_pub_content,
        )
        self.assertEqual(
            (repo / "secrets" / "adbkey.pub").read_text(encoding="utf-8"),
            adb_pub_content,
        )

        other_root = self.root / "other-mnt"
        bs_res = run_secrets("bootstrap", str(other_root))
        self.assertEqual(bs_res.returncode, 0, bs_res.stdout + bs_res.stderr)
        other_key = other_root / "etc" / "agenix" / "master.key"
        self.assertEqual(other_key.read_text(encoding="utf-8").strip(), master_key_txt)
        self.assertEqual(stat.S_IMODE(other_key.stat().st_mode), 0o400)

        # Verify explicit path support for `secrets import-rclone <FILE>` without ~/.config/rclone/rclone.conf
        rclone_cfg.unlink()
        explicit_rclone = self.root / "runtime-reconnect-rclone.conf"
        explicit_rclone_content = "[gdrive]\ntype = drive\nscope = drive\ntoken = {\"access_token\":\"explicit-tok\"}\n"
        explicit_rclone.write_text(explicit_rclone_content, encoding="utf-8")
        exp_res = run_secrets("import-rclone", str(explicit_rclone))
        self.assertEqual(exp_res.returncode, 0, exp_res.stdout + exp_res.stderr)
        self.assertNotIn("explicit-tok", exp_res.stdout + exp_res.stderr)
        decrypted_explicit = subprocess.check_output(
            ["age", "--decrypt", "-i", str(host_key), str(repo / "secrets" / "rclone-conf.age")],
            env=env,
            text=True,
        )
        self.assertEqual(decrypted_explicit, explicit_rclone_content)


class BootStagedRestoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="restore-boot-stage-")
        self.root = Path(self.tmp.name)
        self.home = self.root / "runner-home"
        self.home.mkdir()
        self.restore_root = self.root / "restore-root"
        (self.restore_root / "home" / "mitac").mkdir(parents=True)
        self.state_dir = self.root / "state"
        self.stage_parent = self.root / "stage-parent"
        self.stage_parent.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.sudo_log = self.root / "sudo.log"

        sudo_shim = self.bin / "sudo"
        sudo_shim.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'printf "%s\\n" "$*" >>"$SUDO_LOG"\n'
            'if [[ ${1:-} == chown ]]; then exit 0; fi\n'
            'exec "$@"\n',
            encoding="utf-8",
        )
        sudo_shim.chmod(0o700)

        id_shim = self.bin / "id"
        id_shim.write_text(
            "#!/usr/bin/env bash\n"
            'if [[ ${1:-} == -un ]]; then printf "mitac\\n"; exit 0; fi\n'
            'exec /usr/bin/env id "$@"\n',
            encoding="utf-8",
        )
        id_shim.chmod(0o700)

        self.fixture_stage = self.root / "fixture-stage"
        (self.fixture_stage / "home" / "mitac" / ".local" / "share" / "fonts" / "hiragino-otf").mkdir(parents=True)
        (self.fixture_stage / "home" / "mitac" / ".bashrc").write_text("# restored-on-boot\n", encoding="utf-8")
        (
            self.fixture_stage
            / "home"
            / "mitac"
            / ".local"
            / "share"
            / "fonts"
            / "hiragino-otf"
            / "Hiragino.otf"
        ).write_bytes(b"OTTO-test-font")
        (self.fixture_stage / "run" / "restic-backups-home" / "system" / "bluetooth").mkdir(parents=True)
        (self.fixture_stage / "run" / "restic-backups-home" / "system" / "bluetooth" / "info").write_text(
            "bt-paired=1\n", encoding="utf-8"
        )

        self.fake_snap_id = "b" * 64
        restic_shim = self.bin / "restic"
        restic_shim.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            '[[ -n ${RESTIC_PASSWORD_FILE:-} && -r $RESTIC_PASSWORD_FILE ]] || exit 1\n'
            'case "${1:-}" in\n'
            f'  snapshots) printf \'[{{"id":"{self.fake_snap_id}"}}]\\n\' ;;\n'
            '  stats) printf \'{"total_size":1024}\\n\' ;;\n'
            '  restore) cp -a -- "${FIXTURE_STAGE_TREE}/." "$4/" ;;\n'
            "esac\n",
            encoding="utf-8",
        )
        restic_shim.chmod(0o700)

        rclone_shim = self.bin / "rclone"
        rclone_shim.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            '[[ -n ${RCLONE_CONFIG:-} && -r $RCLONE_CONFIG ]] || exit 1\n'
            'case "${1:-}" in\n'
            '  listremotes) printf "gdrive:\\n" ;;\n'
            '  about) printf "Total: 100 GiB\\n" ;;\n'
            "esac\n",
            encoding="utf-8",
        )
        rclone_shim.chmod(0o700)

        self.agenix_dir = self.root / "run-agenix"
        self.agenix_dir.mkdir()
        self.agenix_pw = self.agenix_dir / "restic-home-password"
        self.agenix_pw.write_text("agenix-passphrase\n", encoding="utf-8")
        self.agenix_rclone = self.agenix_dir / "rclone-conf"
        self.agenix_rclone.write_text("[gdrive]\ntype = drive\nscope = drive\n", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def base_env(self, **extra):
        env = os.environ.copy()
        env.pop("RCLONE_CONFIG", None)
        env.pop("RESTIC_PASSWORD", None)
        env.pop("RESTIC_PASSWORD_FILE", None)
        env.pop("RESTIC_PASSWORD_COMMAND", None)
        env.pop("RESTIC_REPOSITORY", None)
        env.update(
            {
                "HOME": str(self.home),
                "PATH": f"{self.bin}:{env.get('PATH', '')}",
                "RESTORE_ROOT": str(self.restore_root),
                "RESTORE_STATE_DIR": str(self.state_dir),
                "RESTORE_STAGE_PARENT": str(self.stage_parent),
                "RESTORE_NO_RBW": "1",
                "AGENIX_RESTIC_PASSWORD": str(self.agenix_pw),
                "AGENIX_RCLONE_CONF": str(self.agenix_rclone),
                "FIXTURE_STAGE_TREE": str(self.fixture_stage),
                "SUDO_LOG": str(self.sudo_log),
            }
        )
        env.update(extra)
        return env

    def run_restore(self, args, env=None):
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            env=env or self.base_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )

    def test_stage_for_boot_defer_commit_status_and_apply(self):
        target_home = self.restore_root / "home" / "mitac"
        (target_home / ".bashrc").write_text("# original-live\n", encoding="utf-8")

        res = self.run_restore(["--stage-for-boot", "--defer-commit", "--from", "vaio"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        staging_manifest = self.state_dir / "pending.staging.json"
        pending_manifest = self.state_dir / "pending.json"
        self.assertTrue(staging_manifest.is_file())
        self.assertFalse(pending_manifest.exists())

        # Live home and system state must remain untouched during staging,
        # except Hiragino fonts which are pre-placed for `rebuild --impure`.
        self.assertEqual((target_home / ".bashrc").read_text(encoding="utf-8"), "# original-live\n")
        self.assertEqual(
            (target_home / ".local" / "share" / "fonts" / "hiragino-otf" / "Hiragino.otf").read_bytes(),
            b"OTTO-test-font",
        )
        self.assertFalse((self.restore_root / "var" / "lib" / "bluetooth" / "info").exists())

        status_staging = self.run_restore(["--restore-status"])
        self.assertEqual(status_staging.returncode, 0, status_staging.stdout + status_staging.stderr)
        self.assertIn("pending.staging.json", status_staging.stdout)

        # Commit pending manifest (simulates `rebuild --restore` after nixos-rebuild switch succeeds).
        staging_manifest.rename(pending_manifest)
        meta = json.loads(pending_manifest.read_text(encoding="utf-8"))
        stage_dir = Path(meta["stage_dir"])
        self.assertTrue(stage_dir.is_dir())
        self.assertEqual(meta["snapshot_id"], self.fake_snap_id)

        # Reject duplicate staging while a pending restore exists.
        dup = self.run_restore(["--stage-for-boot", "--from", "vaio"])
        self.assertNotEqual(dup.returncode, 0)

        # Apply staged restore (simulates mitac-restore-apply.service on next boot).
        apply_res = self.run_restore(["--apply-staged"])
        self.assertEqual(apply_res.returncode, 0, apply_res.stdout + apply_res.stderr)

        self.assertEqual((target_home / ".bashrc").read_text(encoding="utf-8"), "# restored-on-boot\n")
        self.assertEqual(
            (self.restore_root / "var" / "lib" / "bluetooth" / "info").read_text(encoding="utf-8"),
            "bt-paired=1\n",
        )
        self.assertFalse(pending_manifest.exists())
        self.assertFalse((self.state_dir / "applying.json").exists())
        self.assertFalse(stage_dir.exists())
        self.assertTrue((self.state_dir / "last-applied.json").is_file())

        status_after = self.run_restore(["--restore-status"])
        self.assertEqual(status_after.returncode, 0, status_after.stdout + status_after.stderr)
        self.assertIn("予約中の次回起動時復元はありません", status_after.stdout)
        self.assertIn(self.fake_snap_id, status_after.stdout)

    def test_cancel_staged_removes_stage_and_manifest(self):
        res = self.run_restore(["--stage-for-boot", "--from", "vaio"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        pending_manifest = self.state_dir / "pending.json"
        meta = json.loads(pending_manifest.read_text(encoding="utf-8"))
        stage_dir = Path(meta["stage_dir"])
        self.assertTrue(stage_dir.is_dir())

        cancel_res = self.run_restore(["--cancel-staged"])
        self.assertEqual(cancel_res.returncode, 0, cancel_res.stdout + cancel_res.stderr)
        self.assertFalse(pending_manifest.exists())
        self.assertFalse(stage_dir.exists())

    def test_apply_staged_missing_stage_marks_failed_without_boot_loop(self):
        res = self.run_restore(["--stage-for-boot", "--from", "vaio"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        pending_manifest = self.state_dir / "pending.json"
        meta = json.loads(pending_manifest.read_text(encoding="utf-8"))
        shutil.rmtree(meta["stage_dir"])

        apply_res = self.run_restore(["--apply-staged"])
        self.assertNotEqual(apply_res.returncode, 0)
        self.assertFalse(pending_manifest.exists())
        self.assertTrue((self.state_dir / "failed.json").is_file())

    def test_apply_staged_cleans_preexisting_files_before_restore(self):
        target_home = self.restore_root / "home" / "mitac"
        (target_home / "initial-junk.txt").write_text("junk\n", encoding="utf-8")
        (target_home / ".config" / "initial-app").mkdir(parents=True, exist_ok=True)
        (target_home / ".config" / "initial-app" / "settings.json").write_text("{}\n", encoding="utf-8")
        stale_bt = self.restore_root / "var" / "lib" / "bluetooth" / "stale-device"
        stale_bt.parent.mkdir(parents=True, exist_ok=True)
        stale_bt.write_text("stale\n", encoding="utf-8")

        # Place stage dir inside target_home to verify stage_dir itself is preserved during cleanup.
        env = self.base_env()
        env["RESTORE_STAGE_PARENT"] = str(target_home)
        res = self.run_restore(["--stage-for-boot", "--from", "vaio"], env=env)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        apply_res = self.run_restore(["--apply-staged"], env=env)
        self.assertEqual(apply_res.returncode, 0, apply_res.stdout + apply_res.stderr)

        self.assertFalse((target_home / "initial-junk.txt").exists())
        self.assertFalse((target_home / ".config" / "initial-app").exists())
        self.assertFalse(stale_bt.exists())
        self.assertEqual((target_home / ".bashrc").read_text(encoding="utf-8"), "# restored-on-boot\n")
        self.assertEqual(
            (self.restore_root / "var" / "lib" / "bluetooth" / "info").read_text(encoding="utf-8"),
            "bt-paired=1\n",
        )

    def test_apply_staged_new_device_cleans_junk_while_preserving_mysettings_and_rbw(self):
        target_home = self.restore_root / "home" / "mitac"
        (target_home / "MySettings" / ".git").mkdir(parents=True, exist_ok=True)
        (target_home / "MySettings" / "flake.nix").write_text("{}\n", encoding="utf-8")
        (target_home / ".config" / "rbw").mkdir(parents=True, exist_ok=True)
        (target_home / ".config" / "rbw" / "config.json").write_text('{"email":"a"}\n', encoding="utf-8")
        (target_home / ".local" / "share" / "rbw").mkdir(parents=True, exist_ok=True)
        (target_home / ".local" / "share" / "rbw" / "device").write_text("dev-1\n", encoding="utf-8")
        (target_home / ".config" / "initial-junk").mkdir(parents=True, exist_ok=True)
        (target_home / ".config" / "initial-junk" / "x").write_text("x\n", encoding="utf-8")
        (target_home / ".local" / "share" / "junk-app").mkdir(parents=True, exist_ok=True)
        (target_home / ".local" / "share" / "junk-app" / "y").write_text("y\n", encoding="utf-8")
        (target_home / "initial-root-junk.txt").write_text("z\n", encoding="utf-8")

        res = self.run_restore(["--stage-for-boot", "--from", "vaio", "--new-device"])
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        apply_res = self.run_restore(["--apply-staged"])
        self.assertEqual(apply_res.returncode, 0, apply_res.stdout + apply_res.stderr)

        # Unwanted initial files are removed.
        self.assertFalse((target_home / "initial-root-junk.txt").exists())
        self.assertFalse((target_home / ".config" / "initial-junk").exists())
        self.assertFalse((target_home / ".local" / "share" / "junk-app").exists())
        # Preserved paths for --new-device survive alongside restored files.
        self.assertEqual((target_home / "MySettings" / "flake.nix").read_text(encoding="utf-8"), "{}\n")
        self.assertEqual(
            (target_home / ".config" / "rbw" / "config.json").read_text(encoding="utf-8"),
            '{"email":"a"}\n',
        )
        self.assertEqual(
            (target_home / ".local" / "share" / "rbw" / "device").read_text(encoding="utf-8"),
            "dev-1\n",
        )
        self.assertEqual((target_home / ".bashrc").read_text(encoding="utf-8"), "# restored-on-boot\n")


if __name__ == "__main__":
    unittest.main()
