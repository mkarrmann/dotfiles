#!/usr/bin/env bash
# Full machine bootstrap. Runs in three stages:
#
#   1. sync.sh  — reflect config: symlinks, generated files, staged unit files.
#                 Safe and idempotent; never disturbs running infrastructure.
#   2. installs — tools and dependencies (network-bound, slow, non-disruptive).
#   3. converge — restarts/reconciles RUNNING services so the machine is live
#                 on the latest code. THIS is the heavy-handed part.
#
# Run init.sh on a new machine, or when you deliberately want everything
# installed and converged. For a quick "apply my dotfile edits" pass that only
# touches config and NEVER restarts infrastructure, run sync.sh instead.
set -uo pipefail

DOTFILES_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_PROFILE="$("$DOTFILES_DIR/bin/dotfiles-profile")" || exit 1
DOTFILES_SCOPE="$("$DOTFILES_DIR/bin/dotfiles-scope")" || exit 1
export DOTFILES_DIR DOTFILES_PROFILE DOTFILES_SCOPE

# --force: restart services that would otherwise wait for active turns to end
# (the Omnigent server, omnigent-opencode's daemon), interrupting those turns.
force_args=()
case "$*" in
  "") ;;
  --force) force_args=(--force) ;;
  *)
    echo "usage: init.sh [--force]" >&2
    exit 2
    ;;
esac

# Failed steps warn and carry on, so the run's last lines say nothing about
# them -- a single upgrade prints ~120 lines of uv package list after its
# warning. Every warning is therefore repeated in a summary on exit, including
# the early exit after a deferred server activation.
init_problems=()
report() {
  local level="$1"
  shift
  echo "$level: $*" >&2
  init_problems+=("$level: $*")
}
warn() { report WARNING "$@"; }
summarize_problems() {
  # Checked last, after anything above that may have restarted the server.
  local stale
  if [[ -x "$DOTFILES_DIR/bin/omnigent-server-config-stale" ]] &&
    stale="$("$DOTFILES_DIR/bin/omnigent-server-config-stale" --package 2>/dev/null)"; then
    init_problems+=("WARNING: $stale")
  fi
  ((${#init_problems[@]})) || return 0
  echo >&2
  echo "init.sh finished with ${#init_problems[@]} problem(s):" >&2
  printf '  %s\n' "${init_problems[@]}" >&2
}
trap summarize_problems EXIT

# ---------------------------------------------------------------------------
# 1. Reflect config: symlinks, generated files, staged systemd/launchd units.
# ---------------------------------------------------------------------------
"$DOTFILES_DIR/sync.sh" || warn "config sync (sync.sh) failed"

# ---------------------------------------------------------------------------
# 2. Installs / dependency bootstrap (network-bound; non-disruptive).
# ---------------------------------------------------------------------------
# Before stage 3 enables the nvs@ units, which would otherwise all race to
# install the plugins at first start.
"$DOTFILES_DIR/bin/nvim-plugins-ensure" \
  || warn "nvim plugin install incomplete; sessions will report missing plugins"

# The MCP client runs on every machine; the worker runs beside the server.
watcher_project="$DOTFILES_DIR/services/omnigent-watcher"
if [[ -f "$watcher_project/uv.lock" ]] && command -v uv &>/dev/null; then
  (cd "$watcher_project" && uv sync --frozen --all-groups) ||
    warn "omnigent-watcher dependency sync failed"
fi

# Cross-agent plugin install: uninstalls dropped plugins, cleans orphan caches,
# installs everything in plugins.list across all agents. No-op if agent-market
# is not on PATH (skips with a single warning).
#
# The config scope (bin/dotfiles-scope) stops here: no Omnigent install, hub
# routing, editor sessions, T3 Code, or service convergence, so a throwaway box
# never registers as an execution host. Stage 4's tool installs still run.
if [[ "$DOTFILES_SCOPE" == config ]]; then
  echo "[config scope] skipping Omnigent, editor sessions and service convergence"
  if [[ "$DOTFILES_PROFILE" == work ]]; then
    "$DOTFILES_DIR/agent_config/bootstrap-plugins" ||
      warn "agent_config/bootstrap-plugins failed"
  fi
elif [[ "$DOTFILES_PROFILE" == work ]]; then
  "$DOTFILES_DIR/agent_config/bootstrap-plugins" ||
    warn "agent_config/bootstrap-plugins failed"

  # The operator CLI runs locally on both hub devservers and on the Mac, which
  # orchestrates authenticated handoffs through x2ssh.
  "$DOTFILES_DIR/bin/omnigent-version-ensure" ||
    warn "omnigent-version-ensure failed: Omnigent was not upgraded (see its error above)"
  hub_project="$DOTFILES_DIR/services/omnigent-hub"
  if [[ -f "$hub_project/uv.lock" ]] && command -v uv &>/dev/null; then
    (cd "$hub_project" && uv sync --frozen --all-groups) ||
      warn "omnigent-hub dependency sync failed"
  fi
  # Resolve routing before the config and agent helpers consume it. The Mac
  # uses its existing localhost proxy and does not need the Linux routing cache.
  routing_ready=true
  if [[ "$(uname -s)" == Linux ]]; then
    routing_ready=false
    if [[ -x "$hub_project/.venv/bin/omnigent-hub" ]]; then
      if "$DOTFILES_DIR/bin/omnigent-server-url" --is-candidate; then
        "$DOTFILES_DIR/bin/omnigent-hub" cache-routing --force-remount --json >/dev/null &&
          routing_ready=true
      else
        "$DOTFILES_DIR/bin/omnigent-hub" discover --json >/dev/null &&
          routing_ready=true
      fi
    fi
    if [[ "$routing_ready" != true ]]; then
      warn "Omnigent routing unavailable; skipping dependent setup and onboarding"
    fi
  fi

  if [[ "$routing_ready" == true ]]; then
    # Omnigent: register the dvsc-core ACP agent so it is offered alongside
    # polly/debby. Idempotent and self-skips where omnigent isn't installed;
    # reconciles the per-host server URL and merges the acp: block of
    # ~/.omnigent/config.yaml. Bundle registration is centralized in
    # omnigent-agents-ensure below. macOS, the standby, and peer clients only
    # reconcile config.yaml; they never open a local chat.db. See
    # bin/omnigent-dvsc-ensure and omnigent_config/agents/dvsc/.
    "$DOTFILES_DIR/bin/omnigent-dvsc-ensure" --config-only ||
      warn "omnigent-dvsc-ensure failed (dvsc ACP config may be stale)"
  fi

  # Omnigent: propagate the shared configuration into ~/.omnigent/config.yaml.
  # Runs here as well as in sync.sh so a fresh bootstrap (where the stage-1
  # sync ran before omnigent was installed and self-skipped) still applies it
  # once the install above completes.
  "$DOTFILES_DIR/bin/omnigent-config-ensure" ||
    warn "omnigent-config-ensure failed (shared config not applied)"

  # Omnigent: shim the managed-Codex login probe. Runs here as well as in sync.sh
  # for the same reason as config-ensure above — the stage-1 sync self-skips when
  # omnigent is not yet installed, and the dismissal half needs its interpreter.
  "$DOTFILES_DIR/bin/omnigent-codex-login-ensure" ||
    warn "omnigent-codex-login-ensure failed (codex-native first turns may fail)"

  if [[ "$(uname -s)" == Linux ]] && command -v systemctl &>/dev/null; then
    # Per-session nvim daemons (nvs@SESSION.service instances).
    # The list is host-scoped, because ~/.config/nvs is dotsync2-managed and so
    # is identical on every devserver; see bin/nvs-sessions-file for which file
    # wins. Lines: `SESSION_NAME [WORKDIR]`. Comments with #, blank ok.
    # Ahead of omnigent-agents-ensure, which exits init.sh when the server
    # activation is deferred; the editor sessions do not depend on it.
    if nvs_sessions="$("$DOTFILES_DIR/bin/nvs-sessions-file")"; then
      while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        # shellcheck disable=SC2086
        set -- $line
        [[ $# -eq 0 ]] && continue
        session="$1"
        workdir="${2:-}"
        "$HOME/bin/nvs-setup" "$session" ${workdir:+"$workdir"} ||
          warn "nvs-setup failed for $session"
      done <"$nvs_sessions"
    fi
  fi

  # T3 Code as a UI over this host's Omnigent sessions, on the hub candidates
  # only (the Mac tunnels to those): one server, t3@checkouts, whose projects
  # are every ~/checkoutN, with bin/omnigent-opencode as its provider; it retires
  # the per-checkout t3@checkoutN servers it replaced. Upgrades the t3 CLI to
  # its pin and restarts the server only onto a new t3. See bin/t3-ensure.
  # Ahead of omnigent-agents-ensure, which exits
  # init.sh when the active hub's server activation is deferred.
  if [[ "$(uname -s)" == Linux ]] && "$DOTFILES_DIR/bin/omnigent-server-url" --is-candidate; then
    "$DOTFILES_DIR/bin/t3-ensure" ${force_args[@]+"${force_args[@]}"} ||
      warn "t3-ensure failed (T3 Code over Omnigent unavailable on this host)"
  fi

  # Omnigent: reconcile all managed builtin agent bundles (claude-sdk, codex,
  # dvsc, and packaged Polly/Debby) so clients offer them. Model/effort choices
  # key off each agent's harness family, so registering the specs is the whole
  # job. Idempotent and self-skips off the active Linux hub; restarts the hub
  # server only after the quiescence check. See bin/omnigent-agents-ensure and
  # omnigent_config/agents/{claude,codex,dvsc}/.
  if [[ "$routing_ready" == true ]]; then
    if ! "$DOTFILES_DIR/bin/omnigent-agents-ensure" ${force_args[@]+"${force_args[@]}"}; then
      report ERROR "Omnigent server activation deferred or failed; skipping further worker convergence. Rerun init.sh when the server can be refreshed."
      exit 1
    fi
  fi

  # The Mac's own T3 Code server, t3@local (launchd, loaded by sync.sh), whose
  # project is ~/dotfiles: its providers and project. See bin/t3-ensure.
  if [[ "$(uname -s)" == Darwin ]]; then
    "$DOTFILES_DIR/bin/t3-ensure" ${force_args[@]+"${force_args[@]}"} ||
      warn "t3-ensure failed (the Mac's T3 Code server unavailable)"
  fi

  # A work Mac is a client. Retire only a desktop worker we installed, during
  # explicit convergence; sync.sh leaves running jobs alone.
  if [[ "$(uname -s)" == Darwin ]]; then
    watcher_plist="$HOME/Library/LaunchAgents/com.mkarrmann.omnigent-watcher.plist"
    if python3 - "$watcher_plist" "$DOTFILES_DIR" <<'PY'
from pathlib import Path
import plistlib
import sys

path = Path(sys.argv[1])
try:
    config = plistlib.loads(path.read_bytes())
except (OSError, ValueError):
    raise SystemExit(1)
arguments = config.get("ProgramArguments") if isinstance(config, dict) else None
expected = str(Path(sys.argv[2]) / "services/omnigent-watcher/.venv/bin/omnigent-watcher")
raise SystemExit(0 if not path.is_symlink() and isinstance(arguments, list) and arguments[:1] == [expected] else 1)
PY
    then
      watcher_job="gui/$UID/com.mkarrmann.omnigent-watcher"
      if launchctl print "$watcher_job" >/dev/null 2>&1 &&
          ! launchctl bootout "$watcher_job"; then
        warn "failed to stop desktop Omnigent watcher"
      else
        rm -f "$watcher_plist"
      fi
    fi
  fi

  # ---------------------------------------------------------------------------
  # 3. Live convergence (Linux). Restarts/reconciles RUNNING services so the
  #    host is live on the latest code and routing. This is the heavy-handed
  #    part that can momentarily disturb in-flight sessions; sync.sh omits all of
  #    it, and the omnigent-hub-reconcile.timer performs the same reconciliation
  #    continuously on its own schedule.
  # ---------------------------------------------------------------------------
  if [[ "$(uname -s)" == "Linux" ]] && command -v systemctl &>/dev/null; then
    if [[ "$routing_ready" == true ]]; then
      # A running service keeps the old ExecStart process across daemon-reload.
      # Refresh an existing client tunnel in place, but do not stop it first: a
      # candidate may temporarily lack a delegated Persistent Storage credential,
      # and its last validated route must remain usable while reconciliation waits.
      systemctl --user try-restart omnigent-client-proxy.service 2>/dev/null || true
      # The watcher was omnigent-diff-watcher.service until it was renamed to
      # match what it actually is. Retire the old one before touching the new
      # one, or two watchers run at once.
      #
      # Keyed on the unit being LOADED, not on its file existing. sync.sh runs
      # first and prunes the dangling unit-file symlink, which leaves systemd
      # reporting the unit as "not-found" while it is still active and running
      # the old code from a directory that no longer exists -- exactly the
      # state this found in production. A file-existence guard can therefore
      # never fire here.
      if systemctl --user is-active --quiet omnigent-diff-watcher.service; then
        systemctl --user stop omnigent-diff-watcher.service 2>/dev/null || true
        echo "stopped omnigent-diff-watcher.service (renamed to omnigent-watcher.service)"
      fi
      systemctl --user disable omnigent-diff-watcher.service 2>/dev/null || true
      rm -f "$HOME/.config/systemd/user/default.target.wants/omnigent-diff-watcher.service"
      # A code pull updates the watcher's venv and sources in place. Restart only
      # when it is already active so the owner loads the new code; try-restart is a
      # no-op on the standby, whose gate and reconciler keep it stopped.
      systemctl --user try-restart omnigent-watcher.service 2>/dev/null || true

      if "$DOTFILES_DIR/bin/omnigent-server-url" --is-candidate; then
        "$DOTFILES_DIR/bin/omnigent-retire-legacy-standby" ||
          warn "failed to retire legacy Omnigent standby launchers"
      fi

      # The private Google Chat bridge runs only beside the central server. Its
      # stable personal policy is tracked; the hub check materializes a private
      # runtime env containing the resolved loopback server URL. Other devservers
      # install the same unit, whose ExecCondition keeps it inactive.
      gchat_project="$DOTFILES_DIR/services/omnigent-google-chat"
      "$DOTFILES_DIR/bin/omnigent-google-chat-ensure" ||
        warn "omnigent-google-chat runtime config generation failed"
      if "$DOTFILES_DIR/bin/omnigent-server-url" --is-candidate &&
        [[ -x /usr/local/bin/meta ]] &&
        [[ -f "$gchat_project/uv.lock" ]] &&
        command -v uv &>/dev/null; then
        (cd "$gchat_project" && uv sync --frozen --all-groups) ||
          warn "omnigent-google-chat dependency sync failed"
      fi

      # The reconcile timer (enabled by sync.sh) enables hub-only services on the
      # active owner and maintains the loopback SSH tunnel elsewhere. Trigger one
      # pass eagerly so a fresh bootstrap converges without waiting for the timer.
      "$DOTFILES_DIR/bin/omnigent-hub" reconcile-services --json >/dev/null ||
        warn "initial Omnigent service reconciliation failed"

      omnigent_onboarded=false
      for _ in $(seq 1 15); do
        if "$DOTFILES_DIR/bin/omnigent-onboard-check"; then
          omnigent_onboarded=true
          break
        fi
        sleep 2
      done
      if [[ "$omnigent_onboarded" != true ]]; then
        warn "Omnigent onboarding did not converge; run 'omnigent-hub status' for the specific failing invariant"
      fi

    fi
  fi

else
  echo "[desktop] skipping work plugins and Omnigent hub setup"
  "$DOTFILES_DIR/bin/omnigent-desktop-ensure" ||
    warn "local Omnigent startup failed"
  # Report only: an upgrade can migrate this machine's chat.db, so it is a
  # deliberate step, run by hand from a plain terminal (docs/omnigent-upgrades.md).
  "$DOTFILES_DIR/bin/omnigent-version-ensure" --check ||
    warn "omnigent-version-ensure --check failed: Omnigent was not upgraded (see above); run $DOTFILES_DIR/bin/omnigent-version-ensure from a plain terminal outside Omnigent"
  if [[ "$(uname -s)" == Linux ]]; then
    "$DOTFILES_DIR/bin/omnigent-desktop-app-ensure" ||
      warn "Omnigent desktop app installation failed"
    "$DOTFILES_DIR/bin/t3-desktop-app-ensure" ||
      warn "T3 Code desktop app installation failed"
    "$DOTFILES_DIR/bin/coredump-size-cap-ensure" ||
      warn "coredump size cap installation failed"
    "$DOTFILES_DIR/bin/earlyoom-ensure" ||
      warn "earlyoom installation failed"
  fi

  # Omnigent config is universal: the managed local server that the host above
  # spawns reads the same ~/.omnigent/config.yaml the hub unit does, and its
  # chat.db takes the same agent bundles. Both run after omnigent-desktop-ensure
  # because that is what installs omnigent on a fresh machine (sync.sh's earlier
  # pass self-skipped without it). The host was just (re)started, so
  # omnigent-agents-ensure normally finds it idle and, when a bundle changed,
  # restarts it once more to load the new definitions; when sessions have
  # already reconnected it prints the restart instead.
  "$DOTFILES_DIR/bin/omnigent-config-ensure" ||
    warn "omnigent-config-ensure failed (shared config not applied)"
  "$DOTFILES_DIR/bin/omnigent-agents-ensure" ${force_args[@]+"${force_args[@]}"} ||
    warn "omnigent-agents-ensure failed (managed agents may be stale in the picker)"

  # One T3 Code server, t3@desktop, whose projects are the workdirs of
  # bin-linux/startup-windows' t3 rows, a UI over this host's Omnigent sessions.
  # Restarts it only onto a new t3. See bin/t3-ensure.
  if [[ "$(uname -s)" == Linux ]]; then
    "$DOTFILES_DIR/bin/t3-ensure" ${force_args[@]+"${force_args[@]}"} ||
      warn "t3-ensure failed (T3 Code over Omnigent unavailable on this desktop)"
  fi
fi

# ---------------------------------------------------------------------------
# 4. Shell & toolchain installs (oh-my-zsh, tpm, cargo, bob, nori, gh, aws).
# ---------------------------------------------------------------------------
# Nori CLI
if ! command -v nori &>/dev/null; then
    "$DOTFILES_DIR/bin/install-or-upgrade-nori" && echo "installed nori" \
        || warn "nori install failed"
fi

# Omnigent TLS front door (macOS only; self-skips elsewhere). Installs caddy
# and reports whether its local CA is trusted -- it deliberately does not TRUST
# it here, since that needs sudo and this script runs unattended at login.
# See bin-macos/omnigent-tls-ensure.
if [[ "$DOTFILES_PROFILE" == work && "$DOTFILES_SCOPE" == full ]]; then
  "$DOTFILES_DIR/bin-macos/omnigent-tls-ensure" \
      || warn "omnigent-tls-ensure failed (desktop app may not connect)"
fi

if [[ ! -d "$HOME/.oh-my-zsh" ]]; then
    KEEP_ZSHRC=yes sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended
    echo "installed oh-my-zsh"
fi

if [[ ! -d "$HOME/.tmux/plugins/tpm" ]]; then
    git clone https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm"
    echo "installed tpm"
fi

if [[ -x "$HOME/.tmux/plugins/tpm/bin/install_plugins" ]]; then
    if ! command -v tmux &>/dev/null; then
        echo "WARNING: tmux not found, skipping plugin install (run prefix + I in tmux later)" >&2
    elif ! tmux list-sessions &>/dev/null; then
        echo "WARNING: tmux server not running, skipping plugin install (run prefix + I in tmux later)" >&2
    else
        tmux set-environment -g TMUX_PLUGIN_MANAGER_PATH "$HOME/.tmux/plugins"
        "$HOME/.tmux/plugins/tpm/bin/install_plugins" && echo "installed tmux plugins" \
            || warn "tmux plugin install failed"
    fi
fi

if ! command -v cargo &>/dev/null; then
    if command -v curl &>/dev/null; then
        curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
            | sh -s -- -y --profile minimal --no-modify-path \
            && echo "installed cargo (via rustup)" \
            || warn "cargo install via rustup failed"
    elif command -v brew &>/dev/null; then
        brew install rust && echo "installed cargo (via brew rust)" \
            || warn "cargo install via brew failed"
    else
        warn "cargo not found and no installer available (need curl or brew)"
    fi
fi

if [[ -f "$HOME/.cargo/env" ]]; then
    # Load cargo for the current run after a fresh rustup install.
    . "$HOME/.cargo/env"
fi

# The oldest rustc the pinned cargo tools below (bin/stylua-ensure,
# bin/rumdl-ensure) build with: a floor, not a pin. Raise it in the same commit
# as a tool pin that needs more (cargo names the version when it refuses).
RUST_MIN_VERSION=1.94
rustc_below_min() {
    local have
    have="$(rustc --version 2>/dev/null | awk '{print $2}')"
    [[ -z "$have" || "$(printf '%s\n%s\n' "$RUST_MIN_VERSION" "$have" | sort -V | head -n1)" != "$RUST_MIN_VERSION" ]]
}
if command -v rustc &>/dev/null && rustc_below_min; then
    if command -v rustup &>/dev/null; then
        echo "[rust] $(rustc --version) is below $RUST_MIN_VERSION; updating the stable toolchain"
        "$DOTFILES_DIR/bin/with-internet" rustup update stable --no-self-update \
            || warn "rustup update failed (pinned cargo tools may not build)"
    fi
    if rustc_below_min; then
        warn "rustc is still below $RUST_MIN_VERSION (no rustup, or the default toolchain is not stable); pinned cargo tools may not build"
    fi
fi

if ! command -v bob &>/dev/null; then
    if command -v cargo &>/dev/null; then
        cargo install bob-nvim && echo "installed bob" \
            || warn "bob install via cargo failed"
    elif command -v brew &>/dev/null; then
        brew install bob && echo "installed bob" \
            || warn "bob install via brew failed"
    else
        warn "bob not found and no installer available (need cargo or brew)"
    fi
fi

# StyLua, pinned so Lua formatting is reproducible across machines. Unlike
# bob above this is version-checked rather than presence-checked, because a
# formatter that drifts between machines rewrites files depending on where you
# edited. See bin/stylua-ensure.
"$DOTFILES_DIR/bin/stylua-ensure" \
    || warn "stylua install failed (Lua formatting will be unavailable)"

# marksman, the Markdown language server. Non-fatal: GitHub release assets are
# not reachable from every host here, and nvim leaves marksman disabled when the
# binary is absent rather than erroring. See bin/marksman-ensure.
"$DOTFILES_DIR/bin/marksman-ensure" \
    || warn "marksman install failed (markdown LSP will stay disabled)"

# rumdl, the Markdown linter nvim uses in place of markdownlint-cli2 (which
# needs a newer Node than devservers ship). Non-fatal: nvim skips Markdown
# linting when the binary is absent. See bin/rumdl-ensure.
"$DOTFILES_DIR/bin/rumdl-ensure" \
    || warn "rumdl install failed (markdown linting will stay disabled)"

# GitHub CLI, latest release into ~/.local/bin. Non-fatal for the same reason
# as marksman: release assets are not reachable from every host, and nothing
# else here depends on it. See bin/gh-ensure.
"$DOTFILES_DIR/bin/gh-ensure" \
    || warn "gh install failed"

# AWS CLI and the AWS Agent Toolkit (aws-mcp server + aws-* skills for every
# detected agent). Desktop only: it is a personal account. Credentials never
# come from dotfiles -- the helper skips the toolkit step, with instructions,
# until `aws login` has been run on this machine. See bin/aws-agent-toolkit-ensure.
if [[ "$DOTFILES_PROFILE" == desktop ]]; then
  "$DOTFILES_DIR/bin/aws-agent-toolkit-ensure" \
      || warn "AWS Agent Toolkit setup failed"
fi
