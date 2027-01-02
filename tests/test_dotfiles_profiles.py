"""Isolated bootstrap checks: python3 -m unittest discover -s tests -p test_dotfiles_profiles.py."""

import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ProfileFixture(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        # Resolved: on macOS mkdtemp hands back /var/..., while Path.resolve()
        # on anything beneath it yields /private/var/..., so a symlink assertion
        # compares two spellings of the same path and fails. /var is a real
        # directory on Linux, which is why this only ever broke on the Mac.
        self.base = Path(temporary.name).resolve()
        self.home = self.base / "home"
        self.bin = self.base / "bin"
        self.dotfiles = self.base / "dotfiles"
        for directory in (self.home, self.bin, self.dotfiles / "bin"):
            directory.mkdir(parents=True)
        self.log = self.base / "calls.log"
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "DOTFILES_DIR": str(self.dotfiles),
            "TEST_CALLS": str(self.log),
            "TEST_PLATFORM": "Linux",
            "TEST_HOST": "desktop.example.net",
            # Tests written before the config scope existed exercise the full
            # one; the scope tests below delete this to reach auto-detection.
            "DOTFILES_SCOPE": "full",
            "LC_ALL": "C",
        }
        self.stub(self.bin / "hostname", 'printf "%s\\n" "$TEST_HOST"')
        self.stub(self.bin / "uname", 'printf "%s\\n" "$TEST_PLATFORM"')
        shutil.copy2(ROOT / "bin/dotfiles-profile", self.dotfiles / "bin/dotfiles-profile")
        shutil.copy2(ROOT / "bin/dotfiles-scope", self.dotfiles / "bin/dotfiles-scope")
        self.stub(
            self.dotfiles / "bin/omnigent-server-url",
            '[[ "${1:-}" == --is-candidate && -n "${TEST_HUB_CANDIDATE:-}" ]]',
        )

    def stub(self, path, body):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        path.chmod(0o755)

    def run_script(self, path):
        return subprocess.run(
            ["/bin/bash", str(path)],
            env=self.env,
            cwd=self.dotfiles,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []


class DotfilesProfileTest(ProfileFixture):
    def profile(self):
        result = self.run_script(self.dotfiles / "bin/dotfiles-profile")
        self.assert_success(result)
        return result.stdout.strip()

    def test_personal_linux_and_mac_default_to_desktop(self):
        for platform in ("Linux", "Darwin"):
            with self.subTest(platform=platform):
                self.env["TEST_PLATFORM"] = platform
                self.assertEqual(self.profile(), "desktop")

    def test_internal_fqdn_detects_work(self):
        self.env["TEST_HOST"] = "devvm123.facebook.com"
        self.assertEqual(self.profile(), "work")

    def test_similar_external_domain_is_not_work(self):
        self.env["TEST_HOST"] = "devvm.facebook.com.example.net"
        self.assertEqual(self.profile(), "desktop")

    def test_work_mac_detected_by_x2ssh(self):
        self.env["TEST_PLATFORM"] = "Darwin"
        self.stub(self.bin / "x2ssh", "exit 99")
        self.assertEqual(self.profile(), "work")

    def test_explicit_profile_overrides_detection(self):
        self.env["TEST_HOST"] = "devvm123.facebook.com"
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assertEqual(self.profile(), "desktop")
        self.env["TEST_HOST"] = "desktop.example.net"
        self.env["DOTFILES_PROFILE"] = "work"
        self.assertEqual(self.profile(), "work")

    def test_profile_file_and_environment_precedence(self):
        self.env["XDG_CONFIG_HOME"] = str(self.base / "custom-config")
        profile = Path(self.env["XDG_CONFIG_HOME"]) / "dotfiles/profile"
        profile.parent.mkdir(parents=True)
        profile.write_text("work\n")
        self.assertEqual(self.profile(), "work")
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assertEqual(self.profile(), "desktop")
        self.env["DOTFILES_PROFILE"] = "auto"
        self.assertEqual(self.profile(), "desktop")

    def test_profile_file_defaults_to_home_config(self):
        del self.env["XDG_CONFIG_HOME"]
        profile = self.home / ".config/dotfiles/profile"
        profile.parent.mkdir(parents=True)
        profile.write_text("work\n")
        self.assertEqual(self.profile(), "work")

    def test_invalid_override_and_file_fail_before_setup(self):
        for value in ("linux", "WORK", "work\ndesktop"):
            with self.subTest(value=value):
                self.env["DOTFILES_PROFILE"] = value
                result = self.run_script(self.dotfiles / "bin/dotfiles-profile")
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(result.stderr.strip())
        del self.env["DOTFILES_PROFILE"]
        profile = self.home / ".config/dotfiles/profile"
        profile.parent.mkdir(parents=True)
        profile.write_text("unknown\n")
        result = self.run_script(self.dotfiles / "bin/dotfiles-profile")
        self.assertNotEqual(result.returncode, 0)


class DotfilesScopeTest(ProfileFixture):
    def setUp(self):
        super().setUp()
        del self.env["DOTFILES_SCOPE"]

    def scope(self):
        result = self.run_script(self.dotfiles / "bin/dotfiles-scope")
        self.assert_success(result)
        return result.stdout.strip()

    def test_work_linux_off_the_hub_hosts_is_config_only(self):
        self.env["TEST_HOST"] = "devvm60090.prn0.facebook.com"
        self.assertEqual(self.scope(), "config")

    def test_hub_candidates_desktops_and_the_work_mac_are_full(self):
        self.env["TEST_HOST"] = "devvm20365.cco0.facebook.com"
        self.env["TEST_HUB_CANDIDATE"] = "1"
        self.assertEqual(self.scope(), "full")
        del self.env["TEST_HUB_CANDIDATE"]
        self.env["TEST_HOST"] = "desktop.example.net"
        for platform in ("Linux", "Darwin"):
            with self.subTest(platform=platform):
                self.env["TEST_PLATFORM"] = platform
                self.assertEqual(self.scope(), "full")
        self.env["TEST_PLATFORM"] = "Darwin"
        self.stub(self.bin / "x2ssh", "exit 99")
        self.assertEqual(self.scope(), "full")

    def test_explicit_scope_overrides_detection(self):
        self.env["TEST_HOST"] = "devvm60090.prn0.facebook.com"
        scope_file = self.home / ".config/dotfiles/scope"
        scope_file.parent.mkdir(parents=True)
        scope_file.write_text("full\n")
        self.assertEqual(self.scope(), "full")
        self.env["DOTFILES_SCOPE"] = "auto"
        self.assertEqual(self.scope(), "config")
        self.env["TEST_HOST"] = "desktop.example.net"
        self.env["DOTFILES_SCOPE"] = "config"
        self.assertEqual(self.scope(), "config")

    def test_invalid_scope_fails_before_setup(self):
        for value in ("services", "FULL"):
            with self.subTest(value=value):
                self.env["DOTFILES_SCOPE"] = value
                result = self.run_script(self.dotfiles / "bin/dotfiles-scope")
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(result.stderr.strip())


class InitProfileTest(ProfileFixture):
    def setUp(self):
        super().setUp()
        del self.env["DOTFILES_DIR"]
        self.script = self.dotfiles / "init.sh"
        shutil.copy2(ROOT / "init.sh", self.script)
        recorder = 'printf "%s %s profile=%s dotfiles=%s\\n" "${0##*/}" "$*" "${DOTFILES_PROFILE:-}" "${DOTFILES_DIR:-}" >> "$TEST_CALLS"'
        self.recorder = recorder
        helpers = (
            "sync.sh", "agent_config/bootstrap-plugins",
            "bin/omnigent-version-ensure",
            "bin/omnigent-desktop-ensure",
            "bin/omnigent-desktop-app-ensure",
            "bin/omnigent-dvsc-ensure", "bin/omnigent-config-ensure",
            "bin/omnigent-codex-login-ensure", "bin/omnigent-agents-ensure",
            "bin/omnigent-google-chat-ensure", "bin/omnigent-retire-legacy-standby",
            "bin/omnigent-onboard-check", "bin/stylua-ensure", "bin/marksman-ensure",
            "bin/install-or-upgrade-nori", "bin-macos/omnigent-tls-ensure",
            "bin/gh-ensure", "bin/aws-agent-toolkit-ensure", "bin/t3-ensure",
            "bin/t3-desktop-app-ensure", "bin/rumdl-ensure", "bin/tree-sitter-ensure",
        )
        for helper in helpers:
            self.stub(self.dotfiles / helper, recorder)
        self.stub(self.dotfiles / "bin/nvs-sessions-file", "exit 1")
        self.stub(self.dotfiles / "bin/omnigent-server-url", "exit 1")
        self.stub(
            self.dotfiles / "bin/omnigent-hub",
            recorder + '\nif [[ "$1" == discover ]]; then exit "${TEST_DISCOVER_EXIT:-0}"; fi',
        )
        for project in ("omnigent-hub", "omnigent-watcher"):
            project_path = self.dotfiles / "services" / project
            project_path.mkdir(parents=True)
            (project_path / "uv.lock").touch()
            self.stub(project_path / ".venv/bin" / project, recorder)
        for tool in ("systemctl", "launchctl", "uv", "cargo", "bob", "nori", "sleep"):
            self.stub(self.bin / tool, recorder)
        self.stub(self.bin / "rustc", "echo rustc 1.94.0")
        self.stub(self.dotfiles / "bin/with-internet", 'exec "$@"')
        for tool in ("curl", "git", "ssh", "x2ssh", "brew", "pip", "pip3"):
            self.stub(self.bin / tool, recorder + "\nexit 91")
        (self.home / ".oh-my-zsh").mkdir()
        (self.home / ".tmux/plugins/tpm").mkdir(parents=True)

    def test_old_system_cargo_bootstraps_rust_once_and_builds_rumdl(self):
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.stub(self.bin / "rustc", "echo rustc 1.93.1")
        # Keep any system rustup out of this fixture.
        self.env["PATH"] = str(self.bin)
        for tool in ("bash", "sh", "awk", "sort", "head", "mkdir", "chmod", "cat", "dirname", "python3"):
            (self.bin / tool).symlink_to(shutil.which(tool))
        self.stub(self.bin / "curl", self.recorder + r"""
cat <<'INSTALL'
set -eu
mkdir -p "$HOME/.cargo/bin"
export PATH="$HOME/.cargo/bin:$PATH"
echo 'export PATH="$HOME/.cargo/bin:$PATH"' > "$HOME/.cargo/env"
echo '#!/bin/sh
echo rustc 1.95.0' > "$HOME/.cargo/bin/rustc"
cat > "$HOME/.cargo/bin/cargo" <<'CARGO'
#!/bin/sh
set -eu
[ "$1 $2" = "install rumdl" ]
[ "$(rustc --version)" = "rustc 1.95.0" ]
while [ "$1" != --version ]; do shift; done
echo "#!/bin/sh
echo rumdl $2" > "$HOME/.cargo/bin/rumdl"
chmod +x "$HOME/.cargo/bin/rumdl"
CARGO
chmod +x "$HOME/.cargo/bin/"*
INSTALL
""")
        shutil.copy2(ROOT / "bin/rumdl-ensure", self.dotfiles / "bin/rumdl-ensure")
        for _ in range(2):
            result = self.run_script(self.script)
            self.assert_success(result)
            self.assertNotIn("rumdl install failed", result.stderr)
            self.assertTrue((self.home / ".cargo/bin/rumdl").is_file(), result.stderr)
        self.assertEqual(sum(line.startswith("curl ") for line in self.calls()), 1)

    def test_desktop_keeps_common_setup_and_skips_work_bootstrap(self):
        for platform in ("Linux", "Darwin"):
            with self.subTest(platform=platform):
                self.env["TEST_PLATFORM"] = platform
                self.env["DOTFILES_PROFILE"] = "desktop"
                self.log.write_text("")
                result = self.run_script(self.script)
                self.assert_success(result)
                calls = self.calls()
                for helper in (
                    "sync.sh", "omnigent-desktop-ensure",
                    "omnigent-config-ensure", "omnigent-agents-ensure",
                    "stylua-ensure", "marksman-ensure", "gh-ensure", "aws-agent-toolkit-ensure",
                ):
                    self.assertTrue(any(line.startswith(helper + " ") for line in calls), calls)
                # Omnigent config is universal, but the hub infrastructure is not.
                universal = ("omnigent-desktop-ensure ", "omnigent-desktop-app-ensure ", "omnigent-version-ensure --check ", "omnigent-config-ensure ", "omnigent-agents-ensure ", "uv sync --frozen --all-groups ")
                forbidden = ("omnigent-", "bootstrap-plugins ", "systemctl ", "launchctl ", "uv ", "curl ", "git ")
                self.assertFalse(any(line.startswith(forbidden) for line in calls if not line.startswith(universal)), calls)
                self.assertEqual(
                    any(line.startswith("omnigent-desktop-app-ensure ") for line in calls),
                    platform == "Linux",
                )
                self.assertEqual(
                    any(line.startswith("t3-ensure ") for line in calls), platform == "Linux", calls
                )
                self.assertEqual(
                    any(line.startswith("t3-desktop-app-ensure ") for line in calls), platform == "Linux", calls
                )
                # The install comes first: on a fresh machine omnigent-desktop-ensure
                # is what puts omnigent (and its python) in place for the other two.
                install = next(index for index, line in enumerate(calls) if line.startswith("omnigent-desktop-ensure "))
                version = next(index for index, line in enumerate(calls) if line.startswith("omnigent-version-ensure "))
                config = next(index for index, line in enumerate(calls) if line.startswith("omnigent-config-ensure "))
                agents = next(index for index, line in enumerate(calls) if line.startswith("omnigent-agents-ensure "))
                self.assertFalse(any(line.startswith("omnigent-watcher ") for line in calls), calls)
                self.assertEqual(sum(line.startswith("uv sync --frozen --all-groups ") for line in calls), 1, calls)
                self.assertLess(install, version, calls)
                self.assertLess(install, config, calls)
                self.assertLess(config, agents, calls)
                self.assertTrue(all("profile=desktop" in line for line in calls), calls)
                self.assertTrue(all(line.endswith(f"dotfiles={self.dotfiles}") for line in calls), calls)

    def test_config_scope_installs_tools_but_no_omnigent_or_services(self):
        del self.env["DOTFILES_SCOPE"]
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_HOST"] = "devvm60090.prn0.facebook.com"
        result = self.run_script(self.script)
        self.assert_success(result)
        calls = self.calls()
        for helper in ("sync.sh", "bootstrap-plugins", "stylua-ensure", "marksman-ensure", "gh-ensure"):
            self.assertTrue(any(line.startswith(helper + " ") for line in calls), calls)
        forbidden = ("omnigent-", "t3-ensure ", "systemctl ", "launchctl ")
        self.assertFalse(any(line.startswith(forbidden) for line in calls), calls)

    def test_install_phase_does_not_open_the_watcher_database(self):
        for candidate in (False, True):
            with self.subTest(candidate=candidate):
                self.env["DOTFILES_PROFILE"] = "work"
                self.log.write_text("")
                self.stub(self.dotfiles / "bin/omnigent-server-url", f"exit {0 if candidate else 1}")
                self.assert_success(self.run_script(self.script))
                calls = self.calls()
                self.assertFalse(any(line.startswith("omnigent-watcher ") for line in calls), calls)
                self.assertEqual(sum(line.startswith("uv sync --frozen --all-groups ") for line in calls), 2, calls)

    def test_failed_server_activation_stops_before_worker_convergence(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.stub(self.dotfiles / "bin/omnigent-server-url", "exit 0")
        self.stub(self.dotfiles / "bin/omnigent-agents-ensure", self.recorder + "\nexit 1")
        result = self.run_script(self.script)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("server activation deferred or failed", result.stderr)
        self.assertIn("server activation deferred or failed", result.stderr.rstrip().splitlines()[-1])
        calls = self.calls()
        self.assertTrue(any(line.startswith("omnigent-agents-ensure ") for line in calls), calls)
        self.assertFalse(any(line.startswith("omnigent-watcher ") for line in calls), calls)
        self.assertFalse(any(line.startswith("systemctl ") for line in calls), calls)
        self.assertFalse(any(line.startswith("omnigent-hub reconcile-services ") for line in calls), calls)

    def test_failed_steps_are_repeated_after_everything_else(self):
        """A warning printed mid-run scrolls out of view (an upgrade prints ~120
        lines of uv output after it), so init.sh repeats it on exit."""
        self.env["DOTFILES_PROFILE"] = "work"
        self.stub(self.dotfiles / "bin/omnigent-version-ensure", self.recorder + "\nexit 1")
        result = self.run_script(self.script)
        self.assert_success(result)
        lines = result.stderr.rstrip().splitlines()
        header = next(i for i, line in enumerate(lines) if line.startswith("init.sh finished with"))
        summary = lines[header + 1:]
        self.assertTrue(summary, result.stderr)
        self.assertTrue(all(line.startswith("  ") for line in summary), result.stderr)
        self.assertTrue(any("omnigent-version-ensure failed" in line for line in summary), result.stderr)

    def test_only_work_lets_init_install_omnigent(self):
        """A desktop upgrade can migrate its chat.db, so init.sh only checks the
        floor there and its warning names the command to run by hand."""
        self.stub(self.dotfiles / "bin/omnigent-version-ensure", self.recorder + "\nexit 1")
        for profile, args in (("work", ""), ("desktop", "--check")):
            with self.subTest(profile=profile):
                self.env["DOTFILES_PROFILE"] = profile
                self.log.write_text("")
                result = self.run_script(self.script)
                self.assert_success(result)
                self.assertEqual(
                    [line for line in self.calls() if line.startswith("omnigent-version-ensure ")],
                    [f"omnigent-version-ensure {args} profile={profile} dotfiles={self.dotfiles}"],
                )
                if profile == "work":
                    self.assertFalse(any(line.startswith("t3-desktop-app-ensure ") for line in self.calls()))
                if profile == "desktop":
                    self.assertIn(
                        f"run {self.dotfiles}/bin/omnigent-version-ensure from a plain terminal outside Omnigent",
                        result.stderr.split("init.sh finished with", 1)[1],
                    )

    def test_a_server_older_than_the_package_is_reported_last(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.stub(
            self.dotfiles / "bin/omnigent-server-config-stale",
            '[[ "$1" == --package ]] || exit 1\necho "server predates omnigent 0.20.0; restart it"',
        )
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertIn(
            "WARNING: server predates omnigent 0.20.0; restart it",
            result.stderr.rstrip().splitlines()[-1],
        )

    def test_worker_restart_follows_successful_server_activation(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.stub(self.dotfiles / "bin/omnigent-server-url", "exit 0")
        result = self.run_script(self.script)
        self.assert_success(result)
        calls = self.calls()
        server = next(index for index, line in enumerate(calls) if line.startswith("omnigent-agents-ensure "))
        worker = next(index for index, line in enumerate(calls) if line.startswith("systemctl --user try-restart omnigent-watcher.service "))
        self.assertLess(server, worker, calls)
        self.assertFalse(any(line.startswith("omnigent-watcher ") for line in calls), calls)

    def test_work_discovers_routing_before_dependents(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.assert_success(self.run_script(self.script))
        calls = self.calls()
        discovery = next(index for index, line in enumerate(calls) if line.startswith("omnigent-hub discover "))
        for helper in ("omnigent-dvsc-ensure", "omnigent-agents-ensure", "omnigent-google-chat-ensure", "omnigent-onboard-check"):
            index = next(index for index, line in enumerate(calls) if line.startswith(helper + " "))
            self.assertGreater(index, discovery, calls)
        self.assertTrue(any(line.startswith("bootstrap-plugins ") for line in calls), calls)
        self.assertTrue(any(line.startswith("systemctl ") for line in calls), calls)
        self.assertTrue(any(line.startswith("gh-ensure ") for line in calls), calls)
        self.assertFalse(any(line.startswith("aws-agent-toolkit-ensure ") for line in calls), calls)

    def test_failed_discovery_skips_routing_dependent_operations(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_DISCOVER_EXIT"] = "1"
        self.run_script(self.script)
        calls = self.calls()
        self.assertTrue(any(line.startswith("omnigent-hub discover ") for line in calls), calls)
        forbidden = ("omnigent-dvsc-ensure ", "omnigent-agents-ensure ", "omnigent-google-chat-ensure ", "omnigent-onboard-check ", "omnigent-hub reconcile-services ")
        self.assertFalse(any(line.startswith(forbidden) for line in calls), calls)
        self.assertFalse(any(line.startswith("omnigent-watcher ") for line in calls), calls)
        self.assertEqual(sum(line.startswith("uv sync --frozen --all-groups ") for line in calls), 2, calls)

    def test_failed_discovery_still_provisions_declared_editor_sessions(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_DISCOVER_EXIT"] = "1"
        sessions = self.home / ".config/nvs/sessions"
        sessions.parent.mkdir(parents=True)
        sessions.write_text("# Local editor sessions\ncheckout1 /work/checkout1\n")
        self.stub(self.dotfiles / "bin/nvs-sessions-file", 'printf "%s\\n" "$HOME/.config/nvs/sessions"')
        self.stub(self.home / "bin/nvs-setup", self.recorder)
        self.assert_success(self.run_script(self.script))
        calls = self.calls()
        self.assertTrue(any(line.startswith("omnigent-hub discover ") for line in calls), calls)
        self.assertTrue(any(line.startswith("nvs-setup checkout1 /work/checkout1 ") for line in calls), calls)
        self.assertFalse(any(line.startswith("omnigent-onboard-check ") for line in calls), calls)

    def test_work_mac_keeps_client_setup_without_linux_discovery(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_PLATFORM"] = "Darwin"
        self.assert_success(self.run_script(self.script))
        calls = self.calls()
        for helper in (
            "bootstrap-plugins", "omnigent-version-ensure", "omnigent-dvsc-ensure",
            "omnigent-config-ensure", "omnigent-codex-login-ensure",
            "omnigent-agents-ensure",
        ):
            self.assertTrue(any(line.startswith(helper + " ") for line in calls), calls)
        forbidden = ("systemctl ", "omnigent-hub discover ", "omnigent-hub cache-routing ", "omnigent-onboard-check ", "aws-agent-toolkit-ensure ", "omnigent-tls-ensure ", "t3-ensure ")
        self.assertFalse(any(line.startswith(forbidden) for line in calls), calls)
        self.assertFalse(any(line.startswith("omnigent-watcher ") for line in calls), calls)
        self.assertEqual(sum(line.startswith("uv sync --frozen --all-groups ") for line in calls), 2, calls)
        self.assertTrue(any(line.startswith("gh-ensure ") for line in calls), calls)
        self.assertTrue(all(line.endswith(f"dotfiles={self.dotfiles}") for line in calls), calls)

    def test_work_mac_retires_only_the_managed_desktop_watch_job(self):
        self.env["TEST_PLATFORM"] = "Darwin"
        self.env["DOTFILES_PROFILE"] = "work"
        watcher = self.home / "Library/LaunchAgents/com.mkarrmann.omnigent-watcher.plist"
        watcher.parent.mkdir(parents=True)
        watcher.write_bytes(plistlib.dumps({
            "ProgramArguments": [str(self.dotfiles / "services/omnigent-watcher/.venv/bin/omnigent-watcher")],
        }))
        self.assert_success(self.run_script(self.script))
        self.assertFalse(watcher.exists())
        self.assertTrue(any(line.startswith("launchctl bootout ") and "com.mkarrmann.omnigent-watcher" in line for line in self.calls()))

        foreign = plistlib.dumps({"Label": "com.mkarrmann.omnigent-watcher", "ProgramArguments": ["/custom/watch"]})
        watcher.write_bytes(foreign)
        self.log.write_text("")
        self.assert_success(self.run_script(self.script))
        self.assertEqual(watcher.read_bytes(), foreign)
        self.assertFalse(any("com.mkarrmann.omnigent-watcher" in line for line in self.calls()))


class SyncProfileTest(ProfileFixture):
    def setUp(self):
        super().setUp()
        if not shutil.which("jq", path=self.env["PATH"]):
            self.skipTest("sync.sh needs jq")
        self.script = self.dotfiles / "sync.sh"
        shutil.copy2(ROOT / "sync.sh", self.script)
        sources = (
            ".shell_env", ".shellrc", ".shell_aliases", ".shell_functions",
            ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".zshenv",
            "zshenv.stub",
            ".screenrc", ".inputrc", ".tmux.conf", ".git-prompt.sh",
            "nvim_init.lua", "nvim/lazy-lock.json", "nvim/local/config/meta.lua",
            "nvim/local/plugins/meta.lua", "wofi_config", "sway_config", "ghostty_config",
            "xkb/symbols/my_us_xkb",
            "claude_config/CLAUDE.md", "claude_config/meta-config.toml",
            "claude_config/statusline.sh", "claude_config/obsidian-vault.conf",
            "agent_config/global-development-preferences.md",
            "nori_config/config.toml", "hammerspoon.lua", "aerospace.toml",
            "sketchybar/sketchybarrc",
            "systemd/omnigent-host.service", "systemd/omnigent-hub-reconcile.timer",
            "systemd/desktop/omnigent-host.service",
            "systemd/desktop/app-terminals.slice",
            "systemd/omnigent-opencode.service",
            "systemd/omnigent-watcher.service", "systemd/desktop/omnigent-watcher.service",
            "systemd/t3@.service",
            "systemd/nvs@.service", "systemd/nvs-control.socket", "systemd/nvs-control@.service",
            "omnigent_config/omnigent-desktop-electron.desktop",
        )
        for source in sources:
            path = self.dotfiles / source
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        shutil.copy2(ROOT / "zshenv.stub", self.dotfiles / "zshenv.stub")
        shutil.copy2(ROOT / "bin/omnigent-desktop-ensure", self.dotfiles / "bin/omnigent-desktop-ensure")
        recorder = 'printf "%s %s profile=%s\\n" "${0##*/}" "$*" "${DOTFILES_PROFILE:-}" >> "$TEST_CALLS"'
        for helper in (
            "agent_config/sync-mcps", "bin/omnigent-config-ensure",
            "bin/omnigent-codex-login-ensure", "bin/omnigent-codex-tmp-ensure",
        ):
            self.stub(self.dotfiles / helper, recorder)
        self.stub(self.dotfiles / "bin/omnigent-server-config-stale", recorder + "\nexit 1")
        for tool in ("systemctl", "launchctl"):
            self.stub(self.bin / tool, recorder)
        self.settings = self.home / ".claude/settings.json"
        self.settings.parent.mkdir()
        self.settings.write_text(json.dumps({
            "enabledPlugins": {
                "meta-lsp@claude-templates": True,
                "meta-lsp@agent-market": True,
                "personal@example": True,
            },
            "env": {"PERSONAL_SETTING": "keep"},
            "hooks": {"WorktreeCreate": [{"hooks": [{"type": "command", "command": "stale"}]}]},
        }))

    def test_desktop_sync_skips_work_state_and_preserves_personal_settings(self):
        for platform in ("Linux", "Darwin"):
            with self.subTest(platform=platform):
                self.env["TEST_PLATFORM"] = platform
                self.env["DOTFILES_PROFILE"] = "desktop"
                self.log.write_text("")
                result = self.run_script(self.script)
                self.assert_success(result)
                calls = self.calls()
                # Shared Omnigent config reaches every profile; hub helpers do not.
                self.assertTrue(any(line.startswith("omnigent-config-ensure ") for line in calls), calls)
                self.assertTrue(any(line.startswith("omnigent-server-config-stale ") for line in calls), calls)
                self.assertFalse(any(line.startswith("omnigent-codex-login-ensure ") for line in calls), calls)
                self.assertFalse(any(line.startswith(("systemctl ", "launchctl ")) for line in calls), calls)
                self.assertTrue(any(line.startswith("sync-mcps ") for line in calls), calls)
                self.assertTrue(all("profile=desktop" in line for line in calls), calls)
                self.assertTrue((self.home / ".zshrc").is_symlink())
                self.assertTrue((self.home / ".config/nvim/init.lua").is_symlink())
                if platform == "Linux":
                    self.assertEqual(
                        (self.home / ".config/systemd/user/omnigent-host.service").resolve(),
                        self.dotfiles / "systemd/desktop/omnigent-host.service",
                    )
                    self.assertEqual(
                        (self.home / ".config/systemd/user/omnigent-watcher.service").resolve(),
                        self.dotfiles / "systemd/desktop/omnigent-watcher.service",
                    )
                    self.assertEqual(
                        (self.home / ".config/systemd/user/t3@.service").resolve(),
                        self.dotfiles / "systemd/t3@.service",
                    )
                    self.assertFalse((self.home / "Library/LaunchAgents").exists())
                else:
                    self.assertEqual(
                        [path.name for path in (self.home / "Library/LaunchAgents").iterdir()],
                        ["com.mkarrmann.omnigent-watcher.plist"],
                    )
                self.assertFalse((self.home / ".config/environment.d/omnigent.conf").exists())
                self.assertFalse((self.home / ".hgrc").exists())
                settings = json.loads(self.settings.read_text())
                self.assertNotIn("meta-lsp@claude-templates", settings["enabledPlugins"])
                self.assertTrue(settings["enabledPlugins"]["meta-lsp@agent-market"])
                self.assertTrue(settings["enabledPlugins"]["personal@example"])
                self.assertEqual(settings["env"]["PERSONAL_SETTING"], "keep")
                self.assertEqual(settings["statusLine"]["command"], "~/.claude/statusline.sh")
                # The worktree hooks call wt, which only work machines have.
                self.assertNotIn("WorktreeCreate", settings["hooks"])
                self.assertNotIn("WorktreeRemove", settings["hooks"])

    def test_work_sync_restores_host_and_watcher_units_after_desktop_profile(self):
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assert_success(self.run_script(self.script))
        host_unit = self.home / ".config/systemd/user/omnigent-host.service"
        self.assertEqual(host_unit.resolve(), self.dotfiles / "systemd/desktop/omnigent-host.service")
        watcher_unit = self.home / ".config/systemd/user/omnigent-watcher.service"
        self.assertEqual(watcher_unit.resolve(), self.dotfiles / "systemd/desktop/omnigent-watcher.service")
        self.env["DOTFILES_PROFILE"] = "work"
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertEqual(host_unit.resolve(), self.dotfiles / "systemd/omnigent-host.service")
        self.assertEqual(watcher_unit.resolve(), self.dotfiles / "systemd/omnigent-watcher.service")
        self.assertNotIn("SHADOWED", result.stdout)

    def test_config_scope_sync_links_config_and_stages_only_the_editor_units(self):
        del self.env["DOTFILES_SCOPE"]
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_HOST"] = "devvm60090.prn0.facebook.com"
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertIn("scope: config", result.stdout)
        calls = self.calls()
        self.assertFalse(any(line.startswith("launchctl ") for line in calls), calls)
        # The editor's own units (nvs) and nothing else; the socket is enabled
        # for boot, not started.
        systemctl = [line.split(" profile=")[0] for line in calls if line.startswith("systemctl ")]
        self.assertEqual(systemctl, ["systemctl --user daemon-reload", "systemctl --user enable nvs-control.socket"])
        self.assertEqual(
            sorted(p.name for p in (self.home / ".config/systemd/user").iterdir()),
            ["nvs-control.socket", "nvs-control@.service", "nvs@.service"],
        )
        self.assertFalse((self.home / ".config/environment.d/omnigent.conf").exists())
        self.assertTrue((self.home / ".zshrc").is_symlink())
        self.assertTrue((self.home / ".config/nvim/init.lua").is_symlink())
        self.assertTrue(any(line.startswith("sync-mcps ") for line in calls), calls)
        settings = json.loads(self.settings.read_text())
        self.assertEqual(settings["statusLine"]["command"], "~/.claude/statusline.sh")
        self.assertIn("WorktreeCreate", settings["hooks"])

    def test_nvim_lock_is_per_machine_and_meta_config_is_work_only(self):
        nvim = self.home / ".config/nvim"
        self.env["DOTFILES_PROFILE"] = "desktop"
        # A link an earlier sync.sh made into dotfiles becomes a plain file that
        # keeps the lock it pointed to; none is made where there was none.
        (self.dotfiles / "nvim/lazy-lock.json").write_text('{"plugin": {}}\n')
        nvim.mkdir(parents=True, exist_ok=True)
        (nvim / "lazy-lock.json").symlink_to(self.dotfiles / "nvim/lazy-lock.json")
        self.assert_success(self.run_script(self.script))
        self.assertFalse((nvim / "lazy-lock.json").is_symlink())
        self.assertEqual((nvim / "lazy-lock.json").read_text(), '{"plugin": {}}\n')
        self.assertFalse((nvim / "lua/config/meta.lua").exists())
        self.assertFalse((nvim / "lua/config/local.lua").exists())
        self.env["DOTFILES_PROFILE"] = "work"
        self.assert_success(self.run_script(self.script))
        for kind in ("config", "plugins"):
            self.assertEqual(
                (nvim / f"lua/{kind}/meta.lua").resolve(), self.dotfiles / f"nvim/local/{kind}/meta.lua"
            )
        local = nvim / "lua/config/local.lua"
        self.assertEqual(local.read_text(), 'require("config.meta")\n')
        local.write_text('require("config.meta")\nvim.g.machine_specific = true\n')
        self.assert_success(self.run_script(self.script))
        self.assertIn("machine_specific", local.read_text())

    def test_zshenv_is_a_copy_that_replaces_the_old_link_and_spares_foreign_files(self):
        zshenv = self.home / ".zshenv"
        stub = (self.dotfiles / "zshenv.stub").read_text()
        zshenv.symlink_to(self.dotfiles / ".zshenv")
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertFalse(zshenv.is_symlink())
        self.assertEqual(zshenv.read_text(), stub)
        self.assertNotIn(".zshenv", result.stderr)
        inode = zshenv.stat().st_ino
        result = self.run_script(self.script)
        self.assertNotIn("installed", result.stdout)
        self.assertEqual(zshenv.stat().st_ino, inode)
        # An older stub is replaced; a file sync.sh did not write is not.
        zshenv.write_text(stub.replace("ten minutes", "five minutes"))
        self.assert_success(self.run_script(self.script))
        self.assertEqual(zshenv.read_text(), stub)
        zshenv.write_text("export MINE=1\n")
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertEqual(zshenv.read_text(), "export MINE=1\n")
        self.assertIn(str(zshenv), result.stderr)

    def test_config_scope_on_a_mac_loads_no_launchd_jobs(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["DOTFILES_SCOPE"] = "config"
        self.env["TEST_PLATFORM"] = "Darwin"
        self.assert_success(self.run_script(self.script))
        self.assertFalse(any(line.startswith("launchctl ") for line in self.calls()), self.calls())
        self.assertFalse((self.home / "Library/LaunchAgents").exists())

    def test_work_sync_keeps_internal_services_and_settings(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.assert_success(self.run_script(self.script))
        calls = self.calls()
        self.assertTrue(any(line.startswith("omnigent-config-ensure ") for line in calls), calls)
        self.assertTrue(any(line.startswith("systemctl --user enable --now omnigent-host.service ") for line in calls), calls)
        self.assertTrue((self.home / ".config/environment.d/omnigent.conf").is_file())
        settings = json.loads(self.settings.read_text())
        self.assertNotIn("meta-lsp@claude-templates", settings["enabledPlugins"])
        self.assertTrue(settings["enabledPlugins"]["meta-lsp@agent-market"])
        self.assertTrue(settings["enabledPlugins"]["personal@example"])
        # The capture-diff hook repopulated tool_result payloads for the
        # capture_diff policy. That policy is gone and no tool_result policy
        # replaced it, so re-registering the hook would spawn a subprocess per
        # Bash call for no consumer.
        self.assertNotIn("omnigent-capture-diff", json.dumps(settings["hooks"]))
        self.assertEqual(
            [hook["command"] for entry in settings["hooks"]["WorktreeCreate"] for hook in entry["hooks"]],
            ["bash ~/.claude/hooks/worktree-create.sh"],
        )
        self.assertEqual(
            [hook["command"] for entry in settings["hooks"]["WorktreeRemove"] for hook in entry["hooks"]],
            ["bash ~/.claude/hooks/worktree-remove.sh"],
        )

    def test_lsp_shims_link_fbsource_launchers_on_work_only(self):
        launchers = {
            "pyrefly": "fbcode/scripts/__dotslash_builder__/pyrefly-fbcode/current/pyrefly-fbcode",
            "thrift-lsp": "xplat/vscode/vscode-extensions/thrift/bin/fb-thriftlsp",
        }
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assert_success(self.run_script(self.script))
        for name in launchers:
            self.assertFalse((self.home / ".local/bin" / name).is_symlink())
        self.env["DOTFILES_PROFILE"] = "work"
        self.assert_success(self.run_script(self.script))
        for name in launchers:
            self.assertFalse((self.home / ".local/bin" / name).is_symlink())
        for name, rel in launchers.items():
            self.stub(self.home / "fbsource" / rel, "exit 0")
        self.assert_success(self.run_script(self.script))
        for name, rel in launchers.items():
            self.assertEqual((self.home / ".local/bin" / name).resolve(), self.home / "fbsource" / rel)

    def test_non_lsp_skills_link_into_codex_and_pi_on_work_linux_only(self):
        skill = self.dotfiles / "agent_config/skills-codex/demo"
        skill.mkdir(parents=True)
        (skill / "SKILL.md").write_text("---\nname: demo\ndescription: demo\n---\n")
        (self.home / "checkout1/fbsource").mkdir(parents=True)
        (self.dotfiles / "agent_config/meta-workspace-preferences.md").touch()
        codex_link = self.home / ".codex/skills/demo"
        pi_link = self.home / ".pi/agent/skills/demo"
        for profile, platform in (("desktop", "Linux"), ("desktop", "Darwin"), ("work", "Darwin")):
            with self.subTest(profile=profile, platform=platform):
                self.env["DOTFILES_PROFILE"] = profile
                self.env["TEST_PLATFORM"] = platform
                self.assert_success(self.run_script(self.script))
                self.assertFalse(codex_link.is_symlink())
                self.assertFalse(pi_link.is_symlink())
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_PLATFORM"] = "Linux"
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertEqual(codex_link.resolve(), skill)
        self.assertEqual(pi_link.resolve(), skill)
        self.assertNotIn("SKILL PROBLEMS", result.stdout)
        for claude_skills in (
            self.home / ".claude/skills",
            self.home / "checkout1/.claude/skills",
            self.home / ".agents/skills",
        ):
            self.assertFalse((claude_skills / "demo").exists())
        # Switching back to desktop prunes the work-only non-LSP link.
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assert_success(self.run_script(self.script))
        self.assertFalse(codex_link.exists())
        self.assertFalse(pi_link.exists())

    def test_cross_agent_rules_and_scoped_skills_sync(self):
        global_skill = self.dotfiles / "agent_config/skills/common-skill"
        meta_skill = self.dotfiles / "agent_config/skills/meta-only-skill"
        vendored_skill = self.dotfiles / "agent_config/skills/meta-powertools-vendored/vendored-skill"
        for directory, name in (
            (global_skill, "common-skill"),
            (meta_skill, "meta-only-skill"),
            (vendored_skill, "vendored-skill"),
        ):
            directory.mkdir(parents=True)
            (directory / "SKILL.md").write_text(f"---\nname: {name}\ndescription: {name}\n---\n")
        (self.dotfiles / "agent_config/skills-global.list").write_text("common-skill\n")
        (self.home / "checkout1/fbsource").mkdir(parents=True)
        # An OnDemand's ~/fbcode links into a checkout, and fbcode/ holds a
        # configerator/ directory: not a workspace root.
        repo = self.home.parent / "data/repos/fbsource"
        (repo / ".hg").mkdir(parents=True)
        (repo / "fbcode/configerator").mkdir(parents=True)
        (self.home / "fbcode").symlink_to(repo / "fbcode")
        (self.dotfiles / "agent_config/meta-workspace-preferences.md").touch()
        rules = self.dotfiles / "agent_config/global-development-preferences.md"

        # Work profile: global skills live in ~/.agents/skills; Claude Code's
        # ~/.claude/skills holds every skill; the rest go to ~/.codex/skills and
        # ~/.pi/agent/skills without duplicating the global ones there. A checkout
        # gets no skill links, and loses the ones an older sync.sh made.
        # Another tool's same-named skill in ~/.claude/skills stays, unreported.
        foreign = self.home.parent / "templates/vendored-skill"
        foreign.mkdir(parents=True)
        (self.home / ".claude/skills").mkdir(parents=True, exist_ok=True)
        (self.home / ".claude/skills/vendored-skill").symlink_to(foreign)
        stale = self.home / "checkout1/.claude/skills/meta-only-skill"
        stale.parent.mkdir(parents=True)
        stale.symlink_to(meta_skill)
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["PI_CODING_AGENT_DIR"] = "/tmp/omnigent_pi_ephemeral123"
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertEqual((self.home / ".claude/rules/global-development-preferences.md").resolve(), rules)
        self.assertEqual((self.home / ".codex/AGENTS.md").resolve(), rules)
        self.assertEqual((self.home / ".pi/agent/AGENTS.md").resolve(), rules)
        self.assertEqual((self.home / ".agents/skills/common-skill").resolve(), global_skill)
        self.assertFalse((self.home / ".agents/skills/meta-only-skill").exists())
        self.assertFalse((self.home / ".agents/skills/vendored-skill").exists())
        for name, src in (("common-skill", global_skill), ("meta-only-skill", meta_skill)):
            self.assertEqual((self.home / ".claude/skills" / name).resolve(), src)
        self.assertEqual((self.home / ".claude/skills/vendored-skill").resolve(), foreign)
        self.assertNotIn("SHADOWED", result.stdout)
        for meta_dir in (self.home / ".codex/skills", self.home / ".pi/agent/skills"):
            self.assertEqual((meta_dir / "meta-only-skill").resolve(), meta_skill)
            self.assertEqual((meta_dir / "vendored-skill").resolve(), vendored_skill)
            self.assertFalse((meta_dir / "common-skill").exists())
        self.assertEqual(list((self.home / "checkout1/.claude/skills").iterdir()), [])
        self.assertEqual(
            (self.home / "checkout1/AGENTS.md").resolve(), self.dotfiles / "agent_config/meta-workspace-preferences.md"
        )
        for stray in ("CLAUDE.md", "AGENTS.md", ".claude"):
            self.assertFalse((repo / "fbcode" / stray).exists(), stray)

        # Desktop profile: keeps global skills in ~/.agents/skills and ~/.claude/skills,
        # prunes work meta skills from ~/.codex/skills and ~/.pi/agent/skills.
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assert_success(self.run_script(self.script))
        self.assertEqual((self.home / ".agents/skills/common-skill").resolve(), global_skill)
        self.assertEqual((self.home / ".pi/agent/AGENTS.md").resolve(), rules)
        for work_dir in (self.home / ".codex/skills", self.home / ".pi/agent/skills"):
            self.assertFalse((work_dir / "meta-only-skill").exists())
            self.assertFalse((work_dir / "vendored-skill").exists())
        self.assertFalse((self.home / ".claude/skills/meta-only-skill").exists())
        self.assertEqual((self.home / ".claude/skills/common-skill").resolve(), global_skill)
        self.assertEqual((self.home / ".claude/skills/vendored-skill").resolve(), foreign)

    def test_optional_agents_get_rules_only_where_they_are_installed(self):
        rules = self.dotfiles / "agent_config/global-development-preferences.md"
        roots = (self.home / ".config/muse", self.home / ".gemini")
        cursor = self.home / ".cursor"
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assert_success(self.run_script(self.script))
        for root in (*roots, cursor):
            self.assertFalse(root.exists(), root)
        cursor.mkdir()
        for root in roots:
            root.mkdir(parents=True)
        # Antigravity loads both of its files, so the earlier link must go.
        retired = self.home / ".gemini/config/AGENTS.md"
        retired.parent.mkdir()
        retired.symlink_to(rules)
        self.assert_success(self.run_script(self.script))
        for root in roots:
            self.assertEqual((root / "AGENTS.md").resolve(), rules)
        self.assertFalse(retired.is_symlink())
        self.assertEqual((cursor / "rules/global-development-preferences.mdc").resolve(), rules)

    def test_validate_skill_frontmatter_flags_unquoted_colon_in_description(self):
        bad = self.dotfiles / "agent_config/skills/bad-yaml-skill"
        bad.mkdir(parents=True)
        (bad / "SKILL.md").write_text(
            "---\nname: bad-yaml-skill\ndescription: Breaks strict YAML. Trigger keywords: foo, bar\n---\n"
        )
        good = self.dotfiles / "agent_config/skills/good-yaml-skill"
        good.mkdir(parents=True)
        (good / "SKILL.md").write_text(
            "---\nname: good-yaml-skill\ndescription: >-\n  Valid folded scalar. Trigger keywords: foo, bar\n---\n"
        )
        self.env["DOTFILES_PROFILE"] = "desktop"
        result = self.run_script(self.script)
        self.assert_success(result)
        self.assertIn("bad-yaml-skill: single-line 'description:' has an unquoted ': '", result.stderr)
        self.assertNotIn("good-yaml-skill", result.stderr)

    def test_work_mac_sync_retires_omnigent_and_t3_launchd_jobs(self):
        self.env["DOTFILES_PROFILE"] = "work"
        self.env["TEST_PLATFORM"] = "Darwin"
        self.assert_success(self.run_script(self.script))
        calls = self.calls()
        for helper in ("omnigent-config-ensure", "omnigent-codex-login-ensure"):
            self.assertTrue(any(line.startswith(helper + " ") for line in calls), calls)
        self.assertFalse(any(line.startswith("launchctl bootstrap ") for line in calls), calls)
        for service in ("omnigent-host", "omnigent-tls", "omnigent-tunnel", "omnigent-opencode", "t3-local"):
            self.assertTrue(any(line.startswith("launchctl bootout ") and f"com.mkarrmann.{service}" in line for line in calls), calls)
            self.assertFalse((self.home / "Library/LaunchAgents" / f"com.mkarrmann.{service}.plist").exists())
        self.assertFalse(any(line.startswith("systemctl ") for line in calls), calls)
        self.assertFalse((self.home / ".config/environment.d/omnigent.conf").exists())
        settings = json.loads(self.settings.read_text())
        self.assertTrue(settings["enabledPlugins"]["meta-lsp@agent-market"])

    def test_work_mac_sync_does_not_retire_the_staged_desktop_watch_job(self):
        self.env["TEST_PLATFORM"] = "Darwin"
        self.env["DOTFILES_PROFILE"] = "desktop"
        self.assert_success(self.run_script(self.script))
        watcher = self.home / "Library/LaunchAgents/com.mkarrmann.omnigent-watcher.plist"
        self.assertTrue(watcher.is_file())
        self.env["DOTFILES_PROFILE"] = "work"
        self.log.write_text("")
        self.assert_success(self.run_script(self.script))
        self.assertTrue(watcher.exists())
        self.assertFalse(any("com.mkarrmann.omnigent-watcher" in line for line in self.calls()))


if __name__ == "__main__":
    unittest.main()
