# Cross-agent agent setup

`plugins.list` is the canonical set of `agent-market` plugins installed
on every agent (Claude Code, Codex, Devmate, Metacode). `drop-plugins.list`
is the inverse — plugins kept uninstalled everywhere. MCPs live under
`plugins/custom-mcps/mcps/` and vendored skills under
`skills/meta-powertools-vendored/`.

## What `~/dotfiles/init.sh` wires up automatically

Running `init.sh` (designed to be re-run; idempotent) handles:

Work plugins and internal MCPs below are enabled only in the `work` profile.
The generic Omnigent `watch` MCP is available in both `desktop` and `work`.
`bin/dotfiles-profile` performs the same detection for standalone `sync-mcps`
runs as for `init.sh`/`sync.sh`; see the repository README for overrides.
Desktop runs remove managed internal MCP registrations from existing configs
without removing unrelated personal servers.

Global rules and the `waiting-without-polling` skill encourage completion
notifications and event-driven follow-up instead of repeated model status
checks. Prefer harness-native background tasks, monitors, and channels when
their coverage and lifetime fit. The custom Omnigent watcher is useful for
persistent waits and specialized Meta CI/review subscriptions; installing it
does not make it mandatory for ordinary builds or tests. `watch-anything`
documents the generic tool's limits. For Meta feedback, the custom integration
is the default.
`phabricator-diff-watch` specifies what evidence is needed before replacing it.

1. **Symlinks** global skills (`skills-global.list`) into the cross-agent
   standard `~/.agents/skills/` (natively read by Pi, Codex, OpenCode,
   Devin, and Omnigent) plus `~/.claude/skills/` (for standalone Claude Code
   and Muse; all skills there). On `work` hosts, the other skills link
   into `~/.codex/skills/` and `~/.pi/agent/skills/` (whose
   `.agents/skills` walk stops at the repo root), plus `skills-codex/`
   (non-LSP CLI skills like `glass`) on work Linux. Global rules
   (`global-development-preferences.md`) link into `~/.claude/rules/`,
   `~/.codex/AGENTS.md`, and `~/.pi/agent/AGENTS.md` (and Metacode's
   `opencode.json` `instructions`). Where they are installed, Muse
   (`~/.config/muse/AGENTS.md`) and Antigravity
   (`~/.gemini/AGENTS.md`) get them too. The Grok CLI reads Claude Code's rules,
   skills, MCPs and hooks itself. T3 Code's Grok runs on the Cursor SDK instead
   and gets the rules from `~/.cursor/rules/`, which needs the file's
   `alwaysApply` header; Claude Code strips that header.
2. **Generates** `~/.codex/config.toml` from
   `codex_config/config.template.toml` + `~/.codex/config.local.toml`.
   Work machines also merge `codex_config/config.work.toml`.
   These are parsed and merged recursively: local scalars and arrays replace
   shared values, and local table entries override matching shared entries.
   The generated file is replaced atomically; invalid TOML leaves it intact.
3. **MCPs** — calls `agent_config/sync-mcps all` (backed by
   `agent_config/mcp_registry.py`), which writes the enabled MCP definitions
   from `plugins/custom-mcps/mcps/*.json` into each agent's native config
   (Claude `~/.claude.json.mcpServers`, Codex `[mcp_servers.X]`, Metacode
   `opencode.json.mcp`, Pi `~/.pi/agent/mcp.json`, Muse
   `~/.config/muse/settings.json`, Antigravity
   `~/.gemini/config/mcp_config.json`). The same registry feeds
   `omnigent_config/materialize_agent_overlays.py`, which applies shared
   defaults (`watch`, `blast_radius` for `os_env` specs, and profile MCPs for
   headless harnesses like `harness: pi` that disable native CLI MCP tools)
   when `bin/omnigent-agents-ensure` registers Omnigent bundles. For Metacode
   it also manages `skills.paths` (`agent_config/skills` +
   `meta-powertools-vendored` on `work`; retracted on `desktop`). Definitions
   default to the work profile; portable servers declare
   `"profiles": ["desktop", "work"]`. An optional `"agents"` list restricts a
   definition to named agents; otherwise it reaches every adapter.
   `watch.json` is the shared watcher definition everywhere. Metacode uses
   `OPENCODE_CONFIG_DIR`, falling back to `$XDG_CONFIG_HOME/opencode` or
   `~/.config/opencode`; Pi uses `PI_CODING_AGENT_DIR`, falling back to
   `~/.pi/agent` (mapping ephemeral Omnigent session dirs back to `~/.pi/agent`).
4. **Plugins** — calls `agent_config/bootstrap-plugins`, which uninstalls
   everything in `drop-plugins.list` from every agent, cleans orphan
   plugin caches under `~/.claude/plugins/cache/agent-market/` and
   `~/.codex/plugins/cache/claude-templates/`, then runs `sync apply`
   to install everything in `plugins.list` on every agent. On Linux it
   also installs the agent-market settings in `settings.linux.list` into
   Claude (e.g. `fwdproxy`, without which WebFetch has no network on a
   devserver). Install-only.

So: pull dotfiles → run `init.sh` → every devserver lines up.

Not managed here, by design: the `aws-mcp` server and `aws-*` skills that
`bin/aws-agent-toolkit-ensure` installs on desktop machines. The MCP registry
above owns the authored MCP definitions, while the toolkit provisions AWS
account access and versioned skill downloads from AWS's catalog. The exception
is `mcps/aws.json`, which gives `aws-mcp` to Muse and Antigravity on desktops,
since AWS's installer does not configure them. `sync-mcps`
leaves `mcpServers` entries it does not own alone, and `sync.sh` prunes only
skill symlinks that point into dotfiles, so the toolkit's files survive syncs.

### Codex config and local overrides

Use `sync.sh` to apply config edits, or run
`agent_config/sync-mcps codex --generate-config` for only the Codex config.
This requires Python 3.11+ (or `tomli` installed for an older Python).
`config.local.toml` is a dotfiles convention, consumed by this generator;
Codex reads the resulting `config.toml` and writes its runtime state there.
Examples live in `codex_config/config.local.example.toml`.

Generation combines the shared template and managed MCP definitions, then
applies local overrides. The work profile also loads `config.work.toml` and
registers internal MCPs; desktop generation retracts those internal servers
and retains the portable watcher.
It preserves existing `projects`, `tui`, `notice`,
`features`, `plugins`, and `hooks` tables and unmanaged MCP definitions;
explicit template/local entries take precedence. Put durable preference
overrides in `config.local.toml`, since edits to shared keys in the generated
file are replaced on the next sync. Local MCP overrides also survive a
standalone `sync-mcps codex` run.

For the retired symlink to `dotfiles/codex_config/config.toml`, generation
first backs up the original under the Codex home, migrates differing
preferences and trust entries into `config.local.toml`, and replaces the
symlink with a regular generated file. Existing local overrides win and are
also backed up. The old symlink target is left intact for archival.
Runtime UI state stays in the generated file, and managed MCP definitions
are refreshed from their canonical JSON sources.

Both Codex sync paths honor `CODEX_HOME`, except that an Omnigent native
session's temporary home maps back to `~/.codex`, as in `sync.sh`.

## Enforcing a practice across agents

Prefer an Omnigent policy (`omnigent_config/policy_modules/`) over a per-harness
`PreToolUse` hook. One policy covers every harness Omnigent fronts, because
`native_policy_hook` funnels each harness's native tool call through the policy
engine; hooks cover only what is wired by hand, and miss Codex entirely — it
runs under a private `CODEX_HOME` that does not inherit `~/.codex/hooks.json`.
Claude-only hooks still belong in `claude_config/hooks/`.

Enforcement is not discovery: an agent meets a policy only by being denied,
after it has already spent the turn. So pair one with a skill that explains the
practice beforehand (`no_foreground_wait` ↔ `waiting-without-polling`).

## Skills: where each harness finds them

Every skill in `skills/` (the vendored meta-powertools ones included) reaches
every harness:

- `~/.agents/skills/` (the cross-agent standard, read by Codex, Pi, OpenCode,
  Devin, Muse, Antigravity, Grok and Omnigent): the names in `skills-global.list`.
- `~/.codex/skills/` and `~/.pi/agent/skills/` on work hosts: the rest.
- `~/.claude/skills/` (standalone Claude Code and Muse): all of them on work
  hosts, the global ones elsewhere (as Codex and Pi).
- Metamate 3: all of them, uploaded to its settings by
  `bin/metamate-skills-sync` (its hosted Claude Code loads no
  `~/.claude/skills`), every 15 minutes from the primary hub. Two exceptions:
  the Omnigent-only skills in `skills-metamate-skip.list` stay out, and a
  skill in `skills-metamate/` replaces the same-named one, so a session finds
  the version that works there under the name the global rules use
  (`phabricator-diff-watch` and `waiting-without-polling`: Signals watches and
  Metamate's own wakes instead of the Omnigent watcher).
  `sync.sh` links nothing from `skills-metamate/`.

Nothing is linked into `~/checkoutN/.claude/skills/` any more: Metamate's
hosted Claude Code listed every skill there twice, once from the checkout and
once from its settings. `sync.sh` prunes the links it made there.

`skills-codex/` holds skills for Codex alone, for capabilities Claude already
has natively (e.g. `glass` for semantic code navigation, which Claude gets
from its LSP servers). `sync.sh` links them only into `$CODEX_HOME/skills/`, and
only on work Linux hosts, since they document devserver CLIs.

Skills belonging to a specific fbsource subtree (Sapphire, Presto, …)
are deliberately **not** linked here. They ship in that subtree's own
`.claude/skills/`, and the harness finds them from inside it; hoisting
them to global advertised them in every unrelated tree and pinned them
to one checkout.

### Why `skillListingBudgetFraction` is set

Claude Code renders the skill listing under a byte budget:

    budget = skillListingBudgetFraction * context_tokens * 3

When the listing exceeds it, descriptions are **not** truncated — every
evictable one is dropped, leaving a bare name list with no trigger text,
which makes skills effectively undiscoverable. Claude Code's own bundled
skills are exempt from eviction and so consume the budget first.

The 1M window is selected only when the model id literally contains
`[1m]` (the check is `/\[1m\]/i`). Anything that strips that suffix —
Omnigent spawns `--model claude-opus-5-5` — falls back to 200k, where the
`0.01` default yields just 6,000 chars; the bundled skills alone overrun
that. `sync.sh` therefore sets `0.10` (60,000 chars at 200k) against a
measured ~39,500-char listing.

The fraction is a cap, not a reservation: raising it costs nothing by
itself, but the listing it permits is real per-turn context (~39.5KB,
~13k tokens). To shrink the listing itself, drop unused plugins via
`drop-plugins.list` (plugin skills ignore `skillOverrides`), then set
`skillOverrides: {"<name>": "user-invocable-only"}` for non-plugin
skills that never need advertising.

`skillListingMaxDescChars` is left at its 1536 default — the longest
description today is 1,135 chars, so nothing is truncated.

### Codex's budget is smaller, and AWS skills are gated by `aws-skills.list`

Codex caps its skill catalog at 2% of the model context window
(`codex-rs/ext/skills/src/render.rs`, `SKILL_METADATA_CONTEXT_WINDOW_PERCENT`),
~5,400 tokens on gpt-6-astra's 272k window. Unlike Claude Code it truncates
rather than evicts, handing out description characters round-robin so every
skill keeps the same short prefix; the "Skill descriptions were shortened"
notice means that happened. Write descriptions with the trigger words first,
since the tail is what goes.

Codex reads `~/.agents/skills` as well as `~/.codex/skills`, and the AWS
Agent Toolkit wizard installs its full default set (23 skills, ~4,500
tokens) there and into `~/.claude/skills`. `bin/aws-agent-toolkit-ensure`
therefore reconciles installed AWS skills against `aws-skills.list` after
the wizard, removing everything not named and adding listed ones that are
missing. An empty list means none: the `aws-mcp` server retrieves the same
skills on demand (`search_documentation` → `retrieve_skill`), so a static
copy only buys implicit triggering at 100-270 tokens per skill per turn.
Name a skill there only when it must trigger implicitly, and re-run the
helper. Plugin skills (`~/.codex/plugins`) are not part of this catalog, so
disabling plugins does not buy room.

To measure rather than estimate: `codex debug prompt-input` renders the
exact catalog the model sees, and every truncating render is logged to
`~/.codex/logs_2.sqlite` (target `codex_skills_extension::render_observability`)
with the budget, skill count, and characters cut.

Codex can also disable one skill at a time in `config.toml` — supported by
path or by name:

    [[skills.config]]
    name = "aws-iam"
    enabled = false

but there is no per-root or glob form, and it does nothing for Claude Code,
so the list is the lever here.

### Frontmatter is mandatory

Every `SKILL.md` needs YAML frontmatter with both `name:` and
`description:`. Claude Code derives a missing `name` from the directory
name, but Omnigent rejects the skill and only warns on stderr, so it
silently loads in one harness and not the other. `sync.sh` validates
this and reports `SKILL PROBLEMS` on stderr, alongside `SHADOWED`
entries where a real file at the destination is masking the dotfiles
copy.

## Day-to-day workflow

- **Installed a new plugin** anywhere: run `sync save` then `sync apply`.
- **Decided to drop a plugin**: edit `plugins.list` to remove the line
  AND add the name to `drop-plugins.list` (so it doesn't sneak back in
  via `sync save` and gets actively uninstalled on next bootstrap).
- **Audit drift across agents**: `sync diff`.

The `agent-market` 2-hour systemd cron keeps installed-plugin _versions_
fresh on its own — no manual step.

## Notes

- `sync apply` is install-only (won't auto-uninstall extras — that's
  what `bootstrap-plugins` + `drop-plugins.list` are for).
- `meta-powertools` and `10x-data-scientist` are intentionally dropped
  (~49k chars of skill descriptions). The valuable MCPs are vendored
  at `plugins/custom-mcps/mcps/` and rewired by `sync-mcps`. The
  valuable skills are vendored at `skills/meta-powertools-vendored/`
  and symlinked by `init.sh` (checkout-scoped — see "Skills" above).
  See that dir's `TODO.md` for the staleness problem. Skills that
  claude-templates itself installs (`ci-signals`, `deep-research`,
  `skill-creator`) are deliberately not vendored; `sync.sh` flags any
  overlap on work hosts.
- Codex re-serializes `~/.codex/config.toml` at runtime and strips
  comments. `sync-mcps` parses TOML and replaces managed MCP tables by
  name, so formatting and quoted table names do not affect synchronization.
- Some plugins won't install on every agent — `sync apply` logs
  `(failed — X may not be available for Y)` and keeps going.
- Devmate has no on-disk user config; it inherits from Claude via
  `DOTSYNC_DEVSERVER`. Plugin installs to `--agent devmate` go through
  `agent-market`'s devmate adapter.
