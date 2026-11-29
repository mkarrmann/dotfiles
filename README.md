Not really just dotfiles per se. Any setup scripts and files I want to share across all my machines.

# Mac and Linux

Dotfile git repo.

First run init.sh to symlink dotfiles.

## Desktop and work setup

`init.sh` and `sync.sh` share `bin/dotfiles-profile`. It automatically selects
`work` for a hostname ending in `.facebook.com` or a machine with `x2ssh` on
PATH (the work Mac). Other machines use `desktop`; installing Omnigent alone
does not change that choice. Check the result with `~/dotfiles/bin/dotfiles-profile`.

Both profiles configure the shell, terminal, editor, and ordinary tools.
Desktop setup skips internal plugins/MCPs and the Omnigent hub infrastructure.
Work setup retains the devserver bootstrap sources, work MCPs, Linux services,
and Mac client jobs.
On Linux it discovers routing before running dependent Omnigent setup; failure
skips those dependent steps, while declared Neovim sessions can still start.

A second axis, `bin/dotfiles-scope`, sets how far setup reaches. `full` is the
above. `config` links shell, editor and agent config and installs tools, but
stages, enables and converges no service: no systemd units, launchd jobs,
Omnigent hub or host, nvs sessions or watchers, so nothing registers the box as
an execution host. `auto` picks `config` on a work Linux machine that is not one
of the two hub devservers in `omnigent_config/topology.env` (OnDemands, including
the ones Metamate reserves) and `full` everywhere else. Override it like the
profile, with `DOTFILES_SCOPE` or `~/.config/dotfiles/scope`, but note that
`~/.config` is dotsynced, so that file reaches every machine.

### New machines set themselves up

dotsync restores `~` on a new devserver or OnDemand, but not `~/dotfiles`, so
every link into it dangles. `~/.zshenv` is therefore a regular file, a copy of
`zshenv.stub` that `sync.sh` installs (and dotsync then carries everywhere).
Where `~/dotfiles` exists it just sources `~/dotfiles/.zshenv`. Where it does
not, the first zsh to start (on a Metamate OnDemand, the node daemon's login
environment capture) clones dotfiles and starts `bin/machine-bootstrap`, fully
detached, and returns at once. That runs `sync.sh` (config scope there, see
above), then in parallel: Neovim (devfeature `neovim` and `tree_sitter_cli`,
plugins at the commits in the tracked `nvim/lazy-lock.json`, treesitter parsers,
Mason tools, meta.nvim's language-server extensions; `bin/nvim-plugins-ensure`,
`bin/nvim-tools-ensure`), `bin/jdtls-ensure`, and
`presto-build-cache-setup --from-remote`. Progress, per-step timings and any
failure are in `~/.local/state/machine-bootstrap/` (`log`, `steps`, `done` or
`failed`); an interactive zsh says so while it runs or after it fails. It is
idempotent: rerun `~/dotfiles/bin/machine-bootstrap` to retry.

### Omnigent config is universal

`omnigent_config/` applies on every profile. Every Omnigent process on a
machine reads `~/.omnigent/config.yaml`
(the CLI and host for client preferences, the server for its policies), so
`bin/omnigent-config-ensure` (from `sync.sh` and `init.sh`, both profiles)
deep-merges `omnigent_config/config.shared.yaml` into it everywhere, and
`config.server.yaml` on desktops and the two hub candidates in `topology.env`.
The work hub
unit passes that file as `--config`; the managed local server a desktop's
`omnigent host --server ''` spawns passes it by itself. Both units put
`omnigent_config/policy_modules` and `services/omnigent-watcher/src` on
`PYTHONPATH` so the policies and watcher HTTP router resolve.
The server reads those keys only at boot: `bin/omnigent-server-config-stale`
reports a server older than the sources on this profile's unit.

Generic watch subscriptions are available on every profile. `init.sh` installs
the MCP runtime everywhere; the worker runs beside the server: the active
work hub, the desktop's Linux systemd service, or the desktop's macOS launchd
job. Work clients, including the Mac, reach the active hub over their existing
local forward. Watch commands execute on that server machine. Desktop
`omnigent-desktop-ensure --stage` prepares service files without activation;
the full helper cycles the local server and host, closing connected local
sessions, then starts the worker. Desktop Mac uses native agent MCP settings;
managed agent-store registration remains Linux-only. See
[the watcher documentation](services/omnigent-watcher/README.md).

`bin/omnigent-agents-ensure` (from `init.sh`, both profiles) registers the
agent specs under `omnigent_config/agents/` plus the packaged polly/debby
overlays into the `~/.omnigent/chat.db` this machine's server owns: the active
hub at work, the managed local server on a Linux desktop. `dvsc` is Meta's
devmate and `muse` is Muse Code driven through it (see
[the Muse path note](docs/muse-omnigent-path.md)); both are registered at work
only. After a bundle or config change the
server must restart to see it; the script does so only when nothing is
disturbed -- at work after the hub quiescence check (the server restart leaves
runners alone), on a desktop only when no session is connected, because there
the server lives inside `omnigent-host.service` and restarting it ends every
live session -- and otherwise prints the command and exits 1. What stays
work-only: `agents/dvsc`, `agents/muse`, the hub/reconcile/snapshot/Google Chat services,
`runtime_ext` (Sapling, claude-native tmux self-heal and hook-brace fix), and
`topology.env`.

An agent about to spawn a subagent can list the models this host's Codex or
Claude binary offers with `bin/omnigent-models [codex|claude]`, which reads
Omnigent's per-host probed catalog (the built-in `sys_list_models` tool is
empty here by design). The global `omnigent-models` skill points agents at it
and explains which effort values each harness accepts.

Both profiles install the GitHub CLI into `~/.local/bin` (`bin/gh-ensure`).
Desktop `init.sh` also installs the AWS CLI and, once `aws login` has been run
on that machine, the AWS Agent Toolkit: the `aws-mcp` server written into every
detected agent, plus only the `aws-*` skills named in
`agent_config/aws-skills.list` (`bin/aws-agent-toolkit-ensure`). An empty list
installs none; the MCP server fetches skills on demand instead.
Credentials never live in dotfiles; before login the toolkit step skips with
instructions, and re-running after setup refreshes the skills.

Desktop `init.sh` also installs Omnigent if absent. On Linux, `sync.sh` stages
`systemd/desktop/omnigent-host.service`; `init.sh` enables and restarts it.
The unit runs the standard `omnigent host --server '' --non-interactive`,
which manages a local server and execution host with state under `~/.omnigent`.
Systemd starts it at login (at boot too if user lingering is enabled).
Personal Macs use the native background `omnigent start` lifecycle instead.
Desktop `omnigent claude`, `omnigent codex`, and other commands pass straight
through to the native CLI and use your local agent credentials; an explicit
`--server URL` still selects a remote server. Unlike the work wrapper,
desktop does not inject `OMNIGENT_URL` as a command-line server.

On Debian/Ubuntu amd64 desktops, `init.sh` also installs the Omnigent GUI if
the `omnigent-desktop-electron` package is absent. Its first-install version,
download URL, and SHA-256 are pinned in `omnigent_config/desktop-app.env`;
update all three together when choosing a new release. Existing installations
are left untouched, including older versions; upgrades remain explicit.
The installer uses an interactive sudo/apt prompt. Unattended runs print the
command to run later without downloading or installing anything. To install
only the GUI, run `./bin/omnigent-desktop-app-ensure` in a terminal.
`sync.sh` also links `omnigent_config/omnigent-desktop-electron.desktop` over the package's
launcher entry to pass a Chromium flag that avoids a first-launch crash under sway with
fractional scaling (details in that file).

Linux desktops also get a systemd-coredump size cap (`systemd/desktop/coredump-size-cap.conf`,
installed to `/etc/systemd/coredump.conf.d/` by `bin/coredump-size-cap-ensure`) so a crashing
Electron app cannot fill the root filesystem with a 30 GB core. Needs sudo, so `init.sh` prints
the command when run non-interactively.

Running out of memory kills the offending process instead of freezing the desktop. Workspace
terminals (from `startup-windows` and `$mod+Return`) each run in their own systemd scope under
`app-terminals.slice` (`systemd/desktop/app-terminals.slice`, capped at 80% of RAM, no swap), so a
runaway build inside one gets its largest process OOM-killed while sway and Chrome keep the rest.
`bin-linux/app-scope` does the wrapping. For everything outside that slice, `bin/earlyoom-ensure`
installs `earlyoom` with `systemd/desktop/earlyoom.default`, which acts on low RAM before swap
fills and prefers compilers over browser tabs. Also needs sudo, same as the coredump cap.
Other architectures and distributions skip this package installer. Devservers
and Macs skip it entirely, and `sync.sh` never invokes it. On first launch,
select `http://127.0.0.1:6767`; the app's settings stay machine-local.

Override detection for one invocation with `DOTFILES_PROFILE=work ./init.sh`
(or `desktop`). To persist an exception, put the single word `work`, `desktop`,
or `auto` in `~/.config/dotfiles/profile` (under `$XDG_CONFIG_HOME` if set).
The environment variable wins over that file. Existing devservers and the work
Mac should need no override.

`sync.sh` applies profile-specific config; `init.sh` also installs tools and
converges services. Desktop sync removes previously managed internal MCP
registrations and work Claude plugin settings while preserving unrelated
personal entries. Codex's explicit local MCP overrides still win.
Desktop sync only stages the service link. Desktop init also stops and disables
the work units declared in `systemd/desktop/disabled-units.list`, then hands
the local host role to systemd. It retires only units linked to this checkout;
unrelated custom units are preserved. Host units can switch between the two
managed profiles; a custom host unit is reported as a conflict. Re-running
desktop init restarts the host and can interrupt active Omnigent sessions.
For just this setup, run `bin/omnigent-desktop-ensure` (or `--stage` to only
stage the unit). Installed packages and session history are retained. Desktop
init then runs `bin/omnigent-config-ensure` and `bin/omnigent-agents-ensure`
against the freshly started host (see "Omnigent config is universal" above).

Regression checks use temporary homes and stubbed installers/service managers:

```sh
python3 -m unittest discover -s tests -p test_dotfiles_profiles.py
python3 -m unittest discover -s tests -p test_codex_config.py
python3 -m unittest discover -s tests -p test_omnigent_desktop.py
python3 -m unittest discover -s tests -p test_omnigent_desktop_app.py
python3 -m unittest discover -s tests -p test_omnigent_agents_ensure.py
python3 -m unittest discover -s tests -p test_omnigent_models.py
python3 -m unittest discover -s tests -p test_no_foreground_wait.py
```

## Sway window orchestration (Linux desktops)

`bin-linux/startup-windows` builds and repairs the sway session's workspace
layout. It is the Linux counterpart of `bin-macos/startup-windows` (AeroSpace),
and sway starts it once per session via the `exec` line at the bottom of
`sway_config`. Rebuild on demand with `$mod+Shift+r`, or run
`~/bin/startup-windows` directly; `--dry-run` prints the plan without touching
anything.

| WS  | Contents                                                 |
| --- | -------------------------------------------------------- |
| 1   | local terminal (bare nvim) + Chrome + Omnigent + T3 Code |
| 2   | nvim in `~/dotfiles` + Chrome + Omnigent + T3 Code       |
| 3   | nvim in `~/dev/orchest` + Chrome + Omnigent + T3 Code    |
| 4   | nvim in `~/repos/omnigent` + Chrome + Omnigent + T3 Code |
| 5   | nvim in `~/work/presto` + Chrome + Omnigent + T3 Code    |
| 6   | nvim in `~/gatech` + Chrome + Omnigent + T3 Code         |
| 9   | second-monitor dashboard (Obsidian, Orchest Overview at 30%) |
| Z   | overflow / stray sweep (`$mod+z`)              |

Each standard workspace is laid out as `[ Orchest sidebar | stack ]`: the
Orchest workspace window on the left at 12% of the output (300px floor), and
every other window in one `stacking` container (sway's vertical accordion)
ordered terminal, Chrome, Omnigent, T3 Code, then anything moved there by hand.
The T3 Code window is a Chrome app window on the desktop's one T3 Code server,
opened only while `t3@desktop` is enabled; its new threads start in the
workspace's project, and its sidebar lists every project; see
`docs/t3code-omnigent.md`. Orchest
is launched and its windows claimed by `bin-linux/orchest-open-workspaces`, the
counterpart of the Mac script of the same name. The stack layout is one
constant (`STACK_LAYOUT` in `bin-linux/sway-windows-lib.sh`); `tabbed` is the
alternative if the stacked title rows grate.

Navigation is the AeroSpace chord set on Alt (`aerospace.toml` main mode):
Alt+N / Alt+Shift+N switch and move to workspace N, Alt+h/j/k/l focus,
Alt+j/k cycle the stack and wrap within the workspace (`focus_wrapping
workspace`), Alt+h/l step between sidebar and stack, Alt+i/u cycle workspaces
on the current output, Alt+Tab back-and-forth, Alt+f fullscreen, Alt+z the
overflow workspace. Alt+Shift+N runs `bin-linux/sway-move-to-workspace`, which
re-arranges both workspaces so the moved window joins the destination's stack
instead of landing beside its sidebar. Super keeps everything that is not
navigation (launcher, kill, lock, splits, floating, scratchpad, resize,
`$mod+Shift+r` rebuild); nothing is bound twice.

Workspace-to-monitor pinning is machine-local (`~/.config/sway/config.d/`, see
`sway_config.local.example`), so the dashboard lands on the second monitor
without the script doing any monitor arithmetic of its own — unlike
`bin-macos/arrange-ws11`, which has to resolve the display itself.

Edit the `WORKSPACES` table to change the layout. Terminals run `nvim`
directly in the repo (the Mac's `nvs` exists to keep buffers alive on a remote
devserver across SSH drops, which does not apply locally). A machine that
needs a different layout can drop a `~/.config/sway-windows/layout.sh` that
reassigns `WORKSPACES` / `DASHBOARD_PANES` / `CHROME_CMD`, rather than editing
the repo table.

The script is idempotent and self-healing: a re-run adopts what is already
there, returns displaced windows to their workspace, and sweeps anything
unclaimed to `Z`. It is much smaller than the Mac original because sway
supplies what AeroSpace does not:

- Terminals are identified by an app_id set at launch (`ghostty --class=...`),
  so they need no title matching or creation-order polling. The class must be a
  valid GTK application id — ghostty silently falls back to its default
  otherwise, so `startup-windows` validates every slot before launching.
- Chrome and Omnigent cannot carry a per-window identity (Chrome's second
  window inherits the first's `--class`), so they are claimed by sway marks.
  Marks are globally unique in sway, which makes double-claiming impossible and
  lets a re-run read back the previous run's claims.
- T3 Code windows are Chrome `--app` windows that sway cannot tell apart (an
  app_id fixed by Chrome, one shared title), so each runs in a Chrome profile
  of its own, `~/.t3-workspace-chrome/<slot>`: the profile on the owning
  browser's command line is the identity, and `sw:<ws>:t3` the claim.
- `bin-linux/arrange-workspaces` addresses every window by container id, so
  it never focuses or switches workspaces: a rebuild is invisible from another
  workspace, and a keybind move does not flip the view. A workspace already in
  shape is left byte-identical. Two sway behaviours (from `sway/commands/layout.c`
  and `sway/tree/container.c`) dictate the rebuild order it uses: `layout` on a
  root-level window wraps every child of the workspace, and `split` on a
  workspace's only child sets the workspace layout instead of nesting.
- A window that appears later lands next to whatever is focused. When that is
  the sidebar, `bin-linux/sway-auto-stack` (started by `sway_config`, one per
  compositor) moves it into the stack, which the arranger marks
  `sw:<ws>:stack`. This is the Mac's auto-accordion, event-driven.
- The Orchest sidebar is claimed as `sw:<ws>:orchest`; the sweep also spares
  any window titled `Orchest [` so a sidebar that arrived after the pass is
  not parked on Z (which would teach Orchest that Z is its workspace). Under
  sway the app is an XWayland client with class `@orchest/desktop` and one pid
  for every window; its Overview window (title `Orchest`, no id) opens on the
  focused workspace at launch and is swept to Z like any stray. The prod build
  is launched as the checkout's own `node_modules/.bin/electron` and the CLI
  as `node apps/cli/bin/orchest.js`: sway's exec environment has no `pnpm` on
  PATH. An Orchest failure is a warning; everything else is still swept and
  laid out. Electron's default File/Edit/View menu bar is suppressed in the
  Orchest checkout itself (`Menu.setApplicationMenu(null)`, apps/desktop
  `main.ts`), since a 300px column cannot afford it.
- The Overview is the dashboard's Orchest pane, as on the Mac's workspace 11.
  Its `DASHBOARD_PANES` row carries the `__orchest__` launch sentinel: it is
  never launched by the dashboard pass but placed and claimed
  (`sw:9:orchest-overview`) by `orchest-open-workspaces --overview-workspace`,
  which finds it as the one window of Orchest's pid whose title has no
  workspace id. Panes are laid out in table order, and a row's optional third
  field fixes its percentage of the dashboard. Orchest reopens the Overview
  only at launch, so a closed one is reported by the dashboard pass and comes
  back with the next Orchest start.

Two Linux-specific constraints are load-bearing:

- Omnigent is launched through its **desktop entry**, never
  `/opt/Omnigent/omnigent-desktop-electron` directly, so it inherits
  `--disable-features=WaylandFractionalScaleV1 --ozone-platform=x11` from
  `omnigent_config/omnigent-desktop-electron.desktop`. Without them the GUI
  dies with SIGTRAP under sway: on a first launch on a fractionally scaled
  output, and on the first parent resize after its update overlay reports an
  empty height (an upstream `update_overlay.js` bug, still present in 0.13.0).
  The entry's HACK note has the diagnosis and the removal conditions.
- With the second monitor unplugged, sway puts workspace 9 on the remaining
  output (the Mac script's `external > any non-main > main` fallback), so the
  dashboard is simply `$mod+9` behind the managed workspaces; the run log says
  so with a NOTE.
- Windows are launched directly from the script (`setsid`), not through
  `swaymsg exec`: sway's command parser splits on `;` and mishandles an
  escaped quote followed by an escaped separator, which once cut the
  terminal command in half. The e2e suite runs a deliberately hostile command
  through the whole path to keep it that way.
- `nvim-show` routes to the editor beside the caller, not by directory:
  `bin-linux/nvim-show-resolver` asks Omnigent's Chromium debug endpoint
  (`--remote-debugging-port=0` in the launcher override, port read from
  `~/.config/Omnigent/DevToolsActivePort`) which window is showing the agent's
  session, finds that window in sway by title (a title nonce if titles collide),
  and picks the Neovim running on the same workspace, found through the
  terminal's process tree. `--focus` then brings that terminal tab forward.
  `bin/nvim-show` itself only knows the `nvim-show-resolver` contract; the nvs
  session list stays the devserver equivalent. Covered end to end by
  `tests/test-nvim-show-resolver-e2e.sh` in a headless sway.
- `nvim-show` routes to the editor beside the caller, not by directory:
  `bin-linux/nvim-show-resolver` asks Omnigent's Chromium debug endpoint
  (`--remote-debugging-port=0` in the launcher override, port read from
  `~/.config/Omnigent/DevToolsActivePort`) which window is showing the agent's
  session, finds that window in sway by title (a title nonce if titles collide),
  and picks the Neovim running on the same workspace, found through the
  terminal's process tree. `--focus` then brings that terminal tab forward.
  `bin/nvim-show` itself only knows the `nvim-show-resolver` contract; the nvs
  session list stays the devserver equivalent. Covered end to end by
  `tests/test-nvim-show-resolver-e2e.sh` in a headless sway.
- Additional Omnigent windows need Omnigent ≥ 0.13.0 and `xdotool`
  (`sudo apt install xdotool`). The app is single-instance, a deep link reuses
  an existing window, and a second launch only focuses one, so the
  Server ▸ New Window accelerator (Ctrl+Shift+N, added in 0.13.0 — 0.10.0's
  menu item had none) is synthesized, the same thing the Mac script does by
  clicking that menu item via AppleScript. Omnigent runs as an XWayland client
  (see the launcher override), and `wtype`'s virtual keyboard loses its
  modifiers on the way through XWayland, so the keystroke goes in via XTEST
  (`xdotool`); `wtype` is used only if the app is ever run as a native Wayland
  client again. Omnigent slots are reconciled after every other slot so no
  window is still mapping when the keystroke is sent. An install that cannot
  open more windows (old version, missing tool, a keystroke that opened
  nothing) is reported once and the remaining Omnigent slots are skipped
  rather than each waiting out a timeout. To move an installed app to the
  pinned version: `~/bin/omnigent-desktop-app-ensure --upgrade`.

Regression checks. The first needs no compositor; the second starts a private
headless sway (pinned to `WLR_BACKENDS=headless`, stub apps only, under its own
D-Bus session and runtime dir where `dbus-run-session` exists) and exercises
the real orchestration: dry run, fresh build, idempotent re-run, self-healing,
stray sweep, floating repair, `--no-dashboard`, retired slots, prefix and
`DASHBOARD_WS` overrides, dashboard claims. It never touches the live session
and skips itself if sway, ghostty, or flock is missing.

```sh
./tests/test-sway-windows.sh
./tests/test-sway-windows-e2e.sh
```

## Omnigent topology

`omnigent_config/topology.env` declares the central Omnigent hub shared by the
Mac and every devserver. Linux bootstrap runs an execution host everywhere but
starts the server, prod-network proxy, and Google Chat mobile bridge only on
that hub. The Mac reaches it through the ET tunnel.

The Google Chat space/identity policy is tracked in
`omnigent_config/google-chat.env`; `init.sh` materializes its owner-only runtime
env on the hub. `~/.omnigent/config.yaml` remains local because its host ID is
the unique identity of that physical machine. Bootstrap reconciles its server
routing and ACP declarations without copying that identity.

Agent session naming helpers:

- Claude: managed by Agent Manager (`cn`, `cr`, etc.).
- Codex: lightweight named-session sync is available via shell functions:
  - `con <name> [prompt...]`
  - `cor <name> [prompt...]`
  - `cof <name> [prompt...]`
  - `codex_name <name>`
  - `cols`

Codex name/session mappings are stored in `~/.codex/agents.tsv` (machine-local).

`bin/codex` is the launcher every codex entry point goes through. It picks the
real binary in order: `/usr/local/bin/codex` (Meta's provisioned install, which
owns auth on devservers and the work Mac), `/opt/homebrew/bin/codex`, the
npm global prefix (`$NPM_CONFIG_PREFIX`, else `~/.npm-global`), then PATH. On
machines without a provisioned install this lands on the same install that
codex's own `npm install -g @openai/codex` self-update writes, so accepting an
in-app upgrade actually takes effect. Set `CODEX_LAUNCHER_CANDIDATES` (a
colon-separated list) for layouts the default order misses.

Then download vim relative line numbers from https://www.vim.org/scripts/script.php?script_id=2351

Follow instructions to install, run:

vim RltvNmbr.vba.gz
:so %

# Mac

On mac, run `cp -r CatchMouse.app/ ~/Applications/` to install CatchMouse.

Also install Karabiner-Elements from online and hammerspoon from brew.

# Windows

Press `Windows key` + `r` to open `Run`
Enter `shell:startup`
Copy `.exe` files to this directory
