#!/usr/bin/env bash
# Config reflection only: symlinks, generated config files, and staged
# systemd/launchd unit files. Fast, idempotent, and safe to run as often as
# you like — it NEVER restarts, reconciles, or otherwise disturbs running
# infrastructure. Staged unit changes are picked up on a service's next natural
# restart; new sessions re-read regenerated config on their own.
#
# Run this after editing dotfiles. For a full machine setup that also installs
# tools and converges live services, run init.sh (which runs this first).
#
# In the config scope (bin/dotfiles-scope: throwaway work boxes such as
# OnDemands) it stages no units or jobs beyond the editor's own (nvs), only
# config.
set -uo pipefail

DOTFILES_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_PROFILE="$("$DOTFILES_DIR/bin/dotfiles-profile")" || exit 1
export DOTFILES_DIR DOTFILES_PROFILE
DOTFILES_SCOPE="$("$DOTFILES_DIR/bin/dotfiles-scope")" || exit 1
export DOTFILES_SCOPE
echo "[dotfiles] profile: $DOTFILES_PROFILE, scope: $DOTFILES_SCOPE"

CONFLICTS=()
SKILL_ISSUES=()

link_one() {
  local src="$1"
  local dst="$2"
  local want="${src%/}"

  if [[ ! -e "$src" ]]; then
    echo "ERROR: source missing: $src" >&2
    exit 1
  fi

  if [[ -L "$dst" ]]; then
    local have have_resolved want_resolved
    have="$(readlink "$dst")"
    if [[ "$have" == "$want" || "$have" == "$want/" ]]; then
      return 0
    fi
    if [[ -e "$dst" ]]; then
      have_resolved="$(readlink -f "$dst")"
      want_resolved="$(readlink -f "$want")"
      if [[ "$have_resolved" == "$want_resolved" ]]; then
        return 0
      fi
    fi
    CONFLICTS+=("$dst -> $have (expected $want)")
    return 0
  fi

  # A real file/dir at the destination shadows the dotfiles copy: the dotfiles
  # version is not what gets loaded, so edits to it silently have no effect.
  # Report whether the two agree, since that decides whether the shadow can just
  # be deleted or has local content that must be merged first.
  if [[ -e "$dst" ]]; then
    local kind="file"
    [[ -d "$dst" ]] && kind="directory"
    if diff -rq "$want" "$dst" >/dev/null 2>&1; then
      CONFLICTS+=("$dst — real $kind shadowing $want [identical; safe to replace]")
    else
      CONFLICTS+=("$dst — real $kind shadowing $want [CONTENT DIFFERS; merge first]")
    fi
    return 0
  fi

  ln -s "$src" "$dst"
  echo "linked $dst -> $src"
}

# Install a generated copy of src at dst. For a file that must work before
# ~/dotfiles exists, which a link into it cannot. Replaces a link into dotfiles
# (what older syncs installed) or an older copy, each atomically, so a shell
# reading the old file is unaffected. Anything else at dst is reported, not
# overwritten.
install_copy() {
  local src="$1"
  local dst="$2"
  local marker="Installed by ~/dotfiles/sync.sh"
  local tmp

  if [[ -f "$dst" && ! -L "$dst" ]] && cmp -s "$src" "$dst"; then
    return 0
  fi
  if [[ -L "$dst" ]]; then
    case "$(readlink "$dst")" in
      "$DOTFILES_DIR"/* | "$HOME"/dotfiles/*) ;;
      *)
        CONFLICTS+=("$dst -> $(readlink "$dst") (expected a copy of $src)")
        return 0
        ;;
    esac
  elif [[ -e "$dst" ]] && ! grep -qF "$marker" "$dst"; then
    CONFLICTS+=("$dst — real file not installed by sync.sh, shadowing $src [move its content into dotfiles first]")
    return 0
  fi
  tmp="$(mktemp "$dst.XXXXXX")" &&
    cp "$src" "$tmp" &&
    chmod 644 "$tmp" &&
    mv -f "$tmp" "$dst" ||
    { rm -f "$tmp"; echo "ERROR: could not install $dst" >&2; return 1; }
  echo "installed $dst (copy of $src)"
}

sync_link_dir() {
  local src_dir="$1"
  local dst_dir="$2"
  local pattern="$3"
  local priority_dir="${4:-}"
  local target

  mkdir -p "$dst_dir"

  shopt -s nullglob
  for src in "$src_dir"/$pattern; do
    # Python's bytecode cache for scripts loaded as modules (tests do), gitignored.
    [[ "$(basename "$src")" != __pycache__ ]] || continue
    if [[ -n "$priority_dir" && -e "$priority_dir/$(basename "$src")" ]]; then
      continue
    fi
    link_one "$src" "$dst_dir/$(basename "$src")"
  done
  shopt -u nullglob

  # Remove stale links previously created from this managed source directory.
  shopt -s nullglob
  for dst in "$dst_dir"/$pattern; do
    if [[ -L "$dst" ]]; then
      target="$(readlink "$dst")"
      if [[ "$target" == "$src_dir/"* ]] && [[ ! -e "$target" ]]; then
        rm "$dst"
        echo "removed stale link $dst -> $target"
      fi
    fi
  done
  shopt -u nullglob
}

sync_launchd_plist() {
  local src="$1"
  local dst="$HOME/Library/LaunchAgents/$(basename "$src")"
  local label="$(basename "$src" .plist)"

  if [[ ! -f "$src" ]]; then
    echo "ERROR: launchd plist source missing: $src" >&2
    return 1
  fi

  # Up-to-date copy: nothing to do.
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
    return 0
  fi

  cp "$src" "$dst"
  echo "synced $dst"

  # bootout is harmless if the job isn't loaded; bootstrap (re)loads it
  # under the user's GUI domain so it runs at next login automatically.
  # This restart happens ONLY when the plist content changed — i.e. you
  # edited it and are reflecting that edit, which requires a reload.
  launchctl bootout "gui/$UID/$label" 2>/dev/null || true
  if launchctl bootstrap "gui/$UID" "$dst" 2>/dev/null; then
    echo "loaded $label"
  else
    echo "WARNING: launchctl bootstrap $label failed" >&2
  fi
}

retire_launchd_plist() {
  local label="$1"
  local dst="$HOME/Library/LaunchAgents/${label}.plist"
  launchctl bootout "gui/$UID/$label" 2>/dev/null || true
  if [[ -f "$dst" ]]; then
    rm -f "$dst"
    echo "retired $label"
  fi
}

sync_link_subdirs() {
  local src_parent="$1"
  local dst_parent="$2"
  local required_file="${3:-}"
  local target

  mkdir -p "$dst_parent"

  shopt -s nullglob
  for src in "$src_parent"/*/; do
    if [[ -n "$required_file" ]] && [[ ! -e "$src$required_file" ]]; then
      # A directory whose children contain the marker is a skill collection,
      # such as meta-powertools-vendored, rather than a malformed skill.
      if compgen -G "${src}*/${required_file}" >/dev/null; then
        continue
      fi
      echo "skipped $src (missing $required_file)"
      continue
    fi
    link_one "$src" "$dst_parent/$(basename "$src")"
  done
  shopt -u nullglob

  # Remove stale links previously created from this managed source parent.
  shopt -s nullglob
  for dst in "$dst_parent"/*; do
    if [[ -L "$dst" ]]; then
      target="$(readlink "$dst")"
      if [[ "$target" == "$src_parent/"* ]]; then
        if [[ ! -e "$target" ]] || { [[ -n "$required_file" ]] && [[ ! -e "$target/$required_file" ]]; }; then
          rm "$dst"
          echo "removed stale link $dst -> $target"
        fi
      fi
    fi
  done
  shopt -u nullglob
}

# --- Skill scoping ----------------------------------------------------------
#
# Meta-specific skills are linked into each ~/checkoutN/.claude/skills instead
# of ~/.claude/skills, so they are only advertised while cwd is inside a Meta
# checkout. Both Claude Code and Omnigent walk the ancestor .claude/skills chain
# upward from cwd (verified 2026-08-04), so a skill linked at ~/checkoutN is
# visible from ~/checkoutN/fbsource and ~/checkoutN/configerator alike.
#
# A single global directory advertised ~70 Meta skills in every tree, including
# unrelated ones such as ~/repos/*. Beyond some list length the harness renders
# skills as bare names without their descriptions, which is what makes the
# relevant skill impossible to spot. Skills listed in skills-global.list stay
# global; everything else, including all of meta-powertools-vendored, is scoped.

SKILLS_SRC="$DOTFILES_DIR/agent_config/skills"
SKILLS_VENDORED="$SKILLS_SRC/meta-powertools-vendored"
SKILLS_CODEX="$DOTFILES_DIR/agent_config/skills-codex"
SKILLS_GLOBAL_LIST="$DOTFILES_DIR/agent_config/skills-global.list"

skill_scope() {
  if [[ -f "$SKILLS_GLOBAL_LIST" ]] && grep -qxF -- "$1" "$SKILLS_GLOBAL_LIST"; then
    echo global
  else
    echo meta
  fi
}

# Scope "all" takes every skill. ~/.claude/skills does: Claude Code is told about
# all of them everywhere, as Codex and Pi are. Metamate 3's hosted Claude Code
# loads no ~/.claude/skills (agentcloud spec 2783) and gets them from Metamate
# settings instead (bin/metamate-skills-sync), so they are no longer linked into
# ~/checkoutN/.claude/skills, where such a session listed each one twice.
skill_in_scope() {
  [[ "$2" == all ]] || [[ "$(skill_scope "$1")" == "$2" ]]
}

skill_dirs() {
  local d
  shopt -s nullglob
  for d in "$SKILLS_SRC"/*/ "$SKILLS_VENDORED"/*/; do
    [[ "$(basename "$d")" == "meta-powertools-vendored" ]] && continue
    [[ -e "${d}SKILL.md" ]] || continue
    printf '%s\n' "$d"
  done
  shopt -u nullglob
}

link_skills_scoped() {
  local dst_parent="${1%/}"
  local scope="$2"
  local src name dst target
  mkdir -p "$dst_parent"

  # Drop links this script previously created that no longer belong here:
  # source deleted, scope changed, or scope="none" (prune all managed links).
  shopt -s nullglob
  for dst in "$dst_parent"/*; do
    [[ -L "$dst" ]] || continue
    target="$(readlink "$dst")"
    [[ "$target" == "$SKILLS_SRC/"* ]] || continue
    name="$(basename "$dst")"
    if [[ "$scope" == "none" ]] || [[ ! -e "${target%/}/SKILL.md" ]] || ! skill_in_scope "$name" "$scope"; then
      rm "$dst"
      echo "removed skill link $dst"
    fi
  done
  shopt -u nullglob

  [[ "$scope" == "none" ]] && return 0

  while IFS= read -r src; do
    name="$(basename "$src")"
    skill_in_scope "$name" "$scope" || continue
    # A same-named skill another tool installed here (claude-templates, the
    # agent marketplace: daiquery) is that tool's to keep current, and this
    # harness uses it; the other harnesses get ours.
    if [[ -L "$dst_parent/$name" && "$(readlink "$dst_parent/$name")" != "$SKILLS_SRC/"* ]]; then
      continue
    fi
    link_one "$src" "$dst_parent/$name"
  done < <(skill_dirs)
}

# Skills covering capabilities Claude already has natively (LSP, semantic code
# navigation) via devserver CLIs. Linked into non-LSP harnesses on work Linux
# and pruned elsewhere.
sync_non_lsp_skills() {
  local dst_parent="${1%/}"
  local dst target
  if [[ "$DOTFILES_PROFILE" == work && "$(uname -s)" == Linux ]]; then
    sync_link_subdirs "$SKILLS_CODEX" "$dst_parent" "SKILL.md"
  elif [[ -d "$dst_parent" ]]; then
    shopt -s nullglob
    for dst in "$dst_parent"/*; do
      [[ -L "$dst" ]] || continue
      target="$(readlink "$dst")"
      if [[ "$target" == "$SKILLS_CODEX/"* ]]; then
        rm "$dst"
        echo "removed skill link $dst"
      fi
    done
    shopt -u nullglob
  fi
}

# Claude Code derives a missing `name` from the directory name, but Omnigent
# requires it and drops the skill with only a stderr warning, so treat both
# fields as mandatory rather than letting a skill vanish from one harness.
validate_skill_frontmatter() {
  local d name fm
  shopt -s nullglob
  for d in "$SKILLS_SRC"/*/ "$SKILLS_VENDORED"/*/ "$SKILLS_CODEX"/*/; do
    name="$(basename "$d")"
    [[ "$name" == "meta-powertools-vendored" ]] && continue
    if [[ ! -e "${d}SKILL.md" ]]; then
      SKILL_ISSUES+=("$name: no SKILL.md (directory is not a loadable skill)")
      continue
    fi
    if [[ "$(head -n1 "${d}SKILL.md")" != "---" ]]; then
      SKILL_ISSUES+=("$name: SKILL.md has no YAML frontmatter (loads in neither harness)")
      continue
    fi
    fm="$(awk 'NR>1 && $0=="---"{exit} NR>1' "${d}SKILL.md")"
    grep -qE '^name:' <<<"$fm" ||
      SKILL_ISSUES+=("$name: frontmatter missing 'name:' (Omnigent silently drops it)")
    grep -qE '^description:' <<<"$fm" ||
      SKILL_ISSUES+=("$name: frontmatter missing 'description:' (no trigger text for the model)")
    # Strict YAML parsers (Pi, PyYAML) reject unquoted ": " inside single-line
    # plain scalars such as `description: ... Trigger keywords: ...`.
    if awk '/^description:[[:space:]]+/ {
      sub(/^description:[[:space:]]+/, "");
      c = substr($0, 1, 1);
      if (c != "\"" && c != "\x27" && c != ">" && c != "|" && $0 ~ /:[[:space:]]/) { found = 1; exit }
    } END { exit(found ? 0 : 1) }' <<<"$fm"; then
      SKILL_ISSUES+=("$name: single-line 'description:' has an unquoted ': ' (strict YAML parsers like Pi drop it; use '>-' or quotes)")
    fi
  done
  shopt -u nullglob
}

# Meta only: claude-templates (agent-market) installs some standalone skills for
# Codex by copying into ~/.codex/skills/<name>. If dotfiles also links that name
# there, each update writes upstream's files through the link into this repo, so
# claude-templates must own the skill outright and dotfiles must not ship it.
warn_claude_templates_skill_overlap() {
  local manifest="$HOME/.claude/.claude-templates-manifest.json" d name
  [[ -f "$manifest" ]] || return 0
  shopt -s nullglob
  for d in "$SKILLS_SRC"/*/ "$SKILLS_VENDORED"/*/ "$SKILLS_CODEX"/*/; do
    name="$(basename "$d")"
    [[ "$name" == "meta-powertools-vendored" ]] && continue
    if jq -e --arg n "$name" '.components.skills[$n]' "$manifest" >/dev/null 2>&1; then
      SKILL_ISSUES+=("$name: also installed by claude-templates, which copies it through this link into dotfiles; delete the dotfiles copy")
    fi
  done
  shopt -u nullglob
}

# Top-level dotfiles
for f in \
  .shell_env \
  .shellrc \
  .shell_aliases \
  .shell_functions \
  .bashrc \
  .bash_profile \
  .zshrc \
  .zprofile \
  .screenrc \
  .inputrc \
  .tmux.conf \
  .git-prompt.sh
do
  link_one "$DOTFILES_DIR/$f" "$HOME/$f"
done
# A copy, not a link: on a new machine it is what clones dotfiles in the first
# place (see the file itself).
install_copy "$DOTFILES_DIR/zshenv.stub" "$HOME/.zshenv"

# Neovim
mkdir -p "$HOME/.config/nvim" "$HOME/.config/nvim/lua/config" "$HOME/.config/nvim/lua/plugins" "$HOME/.config/nvim/lua/lib"
link_one "$DOTFILES_DIR/nvim_init.lua" "$HOME/.config/nvim/init.lua"
sync_link_dir "$DOTFILES_DIR/nvim/lua/config" "$HOME/.config/nvim/lua/config" "*.lua"
sync_link_dir "$DOTFILES_DIR/nvim/lua/plugins" "$HOME/.config/nvim/lua/plugins" "*.lua"
sync_link_dir "$DOTFILES_DIR/nvim/lua/lib" "$HOME/.config/nvim/lua/lib" "*.lua"
# lazy-lock.json is per-machine and untracked: lazy.nvim rewrites it on every
# update. Turn the link an earlier sync.sh made into dotfiles back into a plain
# file, keeping the lock it pointed to.
lazy_lock="$HOME/.config/nvim/lazy-lock.json"
if [[ -L "$lazy_lock" && "$(readlink "$lazy_lock")" == "$DOTFILES_DIR/nvim/lazy-lock.json" ]]; then
  if [[ -f "$lazy_lock" ]]; then
    lazy_lock_tmp="$(mktemp "$lazy_lock.XXXXXX")"
    cp "$lazy_lock" "$lazy_lock_tmp"
    chmod 644 "$lazy_lock_tmp"
    mv "$lazy_lock_tmp" "$lazy_lock"
  else
    rm "$lazy_lock"
  fi
fi
# Meta tooling: meta.nvim, Meta language servers, fwdproxy for parser and Mason
# downloads. config/local.lua is the machine-local hook options.lua requires;
# it is created, never rewritten, so a machine can still put its own lines there.
if [[ "$DOTFILES_PROFILE" == work ]]; then
  link_one "$DOTFILES_DIR/nvim/local/config/meta.lua" "$HOME/.config/nvim/lua/config/meta.lua"
  link_one "$DOTFILES_DIR/nvim/local/plugins/meta.lua" "$HOME/.config/nvim/lua/plugins/meta.lua"
  if [[ ! -e "$HOME/.config/nvim/lua/config/local.lua" ]]; then
    printf 'require("config.meta")\n' >"$HOME/.config/nvim/lua/config/local.lua"
    echo "created $HOME/.config/nvim/lua/config/local.lua"
  fi
fi

# ~/bin (platform-specific takes priority over cross-platform)
mkdir -p "$HOME/bin"
case "$(uname -s)" in
  Darwin) platform_bin="$DOTFILES_DIR/bin-macos" ;;
  Linux)  platform_bin="$DOTFILES_DIR/bin-linux" ;;
  *)      platform_bin="" ;;
esac
if [[ -n "$platform_bin" && -d "$platform_bin" ]]; then
  sync_link_dir "$platform_bin" "$HOME/bin" "*"
fi
sync_link_dir "$DOTFILES_DIR/bin" "$HOME/bin" "*" "$platform_bin"

# The meta-lsp-pyrefly and meta-lsp-thrift Claude Code plugins run bare
# `pyrefly` / `thrift-lsp`, which Meta hosts do not put on PATH; both ship as
# DotSlash launchers inside fbsource. Expose them from the first standard
# checkout that has them. Skipped where none does, since link_one aborts the
# sync on a missing source.
# TODO: delete once D121294149 and D121294191 land; the plugins then resolve
# these from the session's own checkout and never consult PATH.
if [[ "$DOTFILES_PROFILE" == work ]]; then
  mkdir -p "$HOME/.local/bin"
  for shim in \
    "pyrefly:fbcode/scripts/__dotslash_builder__/pyrefly-fbcode/current/pyrefly-fbcode" \
    "thrift-lsp:xplat/vscode/vscode-extensions/thrift/bin/fb-thriftlsp"; do
    for root in "$HOME/fbsource" "/data/users/${USER:-}/fbsource" "$HOME/checkout1/fbsource"; do
      if [[ -x "$root/${shim#*:}" ]]; then
        link_one "$root/${shim#*:}" "$HOME/.local/bin/${shim%%:*}"
        break
      fi
    done
  done
fi

# wofi
mkdir -p "$HOME/.config/wofi"
link_one "$DOTFILES_DIR/wofi_config" "$HOME/.config/wofi/config"

# sway
mkdir -p "$HOME/.config/sway"
link_one "$DOTFILES_DIR/sway_config" "$HOME/.config/sway/config"
mkdir -p "$HOME/.config/xkb/symbols"
link_one "$DOTFILES_DIR/xkb/symbols/my_us_xkb" "$HOME/.config/xkb/symbols/my_us_xkb"

# Claude Code
mkdir -p "$HOME/.claude/projects" "$HOME/.claude/rules" "$HOME/.claude/hooks" "$HOME/.claude/meta"
link_one "$DOTFILES_DIR/claude_config/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
link_one "$DOTFILES_DIR/agent_config/global-development-preferences.md" "$HOME/.claude/rules/global-development-preferences.md"
# Clean up stale optional rule links that no longer exist in dotfiles.
if [[ -L "$HOME/.claude/rules/personal-style.md" && ! -e "$HOME/.claude/rules/personal-style.md" ]]; then
  rm "$HOME/.claude/rules/personal-style.md"
  echo "removed stale link $HOME/.claude/rules/personal-style.md"
fi
# Meta tpai rules/skills integration overrides. Kept here rather than left as a
# machine-local file so every host suppresses the duplicate skill injection; see
# claude_config/meta-config.toml for the measurement behind it.
if [[ "$DOTFILES_PROFILE" == work ]]; then
  link_one "$DOTFILES_DIR/claude_config/meta-config.toml" "$HOME/.claude/meta/config.toml"
fi
link_one "$DOTFILES_DIR/claude_config/statusline.sh" "$HOME/.claude/statusline.sh"
# Agent Manager
mkdir -p "$HOME/.claude/agent-manager/bin" "$HOME/.claude/statusline.d"
sync_link_dir "$DOTFILES_DIR/claude_config/agent-manager" "$HOME/.claude/agent-manager/bin" "*.sh"
sync_link_dir "$DOTFILES_DIR/claude_config/agent-manager" "$HOME/.claude/agent-manager/bin" "*.py"
# Obsidian vault config (source of truth for AGENTS.md location)
link_one "$DOTFILES_DIR/claude_config/obsidian-vault.conf" "$HOME/.claude/obsidian-vault.conf"
# Hooks
sync_link_dir "$DOTFILES_DIR/claude_config/hooks" "$HOME/.claude/hooks" "*"
# Retired: the foreground-wait gate briefly shipped as a per-harness PreToolUse
# hook before moving to an Omnigent policy (omnigent_config/policy_modules/),
# which covers every harness from one place. Drop the links it left behind.
for retired_hook in "$HOME"/.claude/hooks/no-foreground-wait.*; do
  if [[ -L "$retired_hook" ]]; then
    rm "$retired_hook"
    echo "removed retired hook $retired_hook"
  fi
done
# Skills
validate_skill_frontmatter
if [[ "$DOTFILES_PROFILE" == work ]]; then
  warn_claude_templates_skill_overlap
fi
# Cross-agent standard skills (agentskills.io): natively discovered by Pi,
# Codex, OpenCode/Metacode, Devin, and Omnigent without per-agent copies.
link_skills_scoped "$HOME/.agents/skills" global
# Standalone Claude Code (and Muse) read ~/.claude/skills rather than ~/.agents/skills:
# every skill there on a work machine, as Codex and Pi get every skill in theirs;
# elsewhere, like them, the global ones.
if [[ "$DOTFILES_PROFILE" == work ]]; then
  link_skills_scoped "$HOME/.claude/skills" all
else
  link_skills_scoped "$HOME/.claude/skills" global
fi
# Omnigent currently creates each private Codex home under
# <session-workspace>/.codex-tmp. Redirect that directory outside Eden so
# SQLite/WAL and transcript writes do not become repository file-change events.
if [[ "$DOTFILES_PROFILE" == work ]]; then
  HGIGNORE_LOCAL="$HOME/.hgignore-local"
  touch "$HGIGNORE_LOCAL"
  if ! grep -Fqx '.codex-tmp/**' "$HGIGNORE_LOCAL"; then
    printf '\nsyntax: glob\n.codex-tmp\n.codex-tmp/**\nsyntax: regexp\n' >>"$HGIGNORE_LOCAL"
    echo "ignored .codex-tmp in $HGIGNORE_LOCAL"
  fi
  touch "$HOME/.hgrc"
  if ! grep -Fqx "ignore.omnigent-codex-tmp = $HGIGNORE_LOCAL" "$HOME/.hgrc"; then
    printf '\n[ui]\nignore.omnigent-codex-tmp = %s\n' "$HGIGNORE_LOCAL" >>"$HOME/.hgrc"
    echo "configured Sapling to read $HGIGNORE_LOCAL"
  fi
  # A workspace root is any real directory directly under $HOME that holds an
  # fbsource or configerator checkout: ~/checkoutN, plus older layouts such as
  # ~/local/configerator. Detecting them beats globbing checkout* so a checkout
  # outside the naming convention still gets its skills.
  #
  # Symlinked candidates count: ~/local is a symlink to the devserver data volume
  # and holds real checkouts. Roots are deduplicated by resolved path so a
  # workspace reachable under two names is only linked once, and the links are
  # created under the resolved path because cwd resolution is physical.
  #
  # $HOME itself is never a candidate (the glob starts one level down), so the
  # ~/fbsource and ~/configerator convenience symlinks cannot promote every
  # directory on the machine into a Meta workspace.
  seen_ws=""
  shopt -s nullglob
  for ws in "$HOME"/*/; do
    [[ -d "${ws}fbsource" || -d "${ws}configerator" ]] || continue
    # A repo checkout is never a workspace root, even though the configerator
    # checkout does contain a directory called configerator/. Linking into one
    # would drop 56 untracked symlinks inside a source repo.
    [[ -e "${ws}.hg" || -e "${ws}.sl" || -e "${ws}.git" ]] && continue
    ws_real="$(readlink -f "${ws%/}")"
    # Nor is a directory inside one: an OnDemand's ~/fbcode links to
    # fbsource/fbcode, which holds a configerator/ directory of its own.
    inside_repo=false
    ancestor="$(dirname "$ws_real")"
    while [[ "$ancestor" != / ]]; do
      if [[ -e "$ancestor/.hg" || -e "$ancestor/.sl" || -e "$ancestor/.git" ]]; then
        inside_repo=true
        break
      fi
      ancestor="$(dirname "$ancestor")"
    done
    [[ "$inside_repo" == false ]] || continue
    if printf '%s\n' "$seen_ws" | grep -Fqx -- "$ws_real"; then
      continue
    fi
    seen_ws="${seen_ws}${seen_ws:+$'\n'}${ws_real}"
    # Prunes the skill links this script once made here (see skill_in_scope).
    link_skills_scoped "$ws_real/.claude/skills" none
    # Workspace-layout rules belong to the checkout, not to every machine, so they
    # live here rather than in global-development-preferences.md. Both names are
    # needed and neither duplicates the other: Claude Code reads only CLAUDE.md
    # (and walks up to it from a subdirectory), Codex reads only AGENTS.md (and
    # only in its own cwd, so it picks this up for sessions started at the
    # workspace root -- the normal case -- while sessions started inside a repo
    # get that repo's own AGENTS.md instead).
    link_one "$DOTFILES_DIR/agent_config/meta-workspace-preferences.md" "$ws_real/CLAUDE.md"
    link_one "$DOTFILES_DIR/agent_config/meta-workspace-preferences.md" "$ws_real/AGENTS.md"
    for repo_name in fbsource configerator; do
      repo_path="$ws_real/$repo_name"
      [[ -e "$repo_path/.hg" ]] || continue
      "$DOTFILES_DIR/bin/omnigent-codex-tmp-ensure" "$repo_path" ||
        echo "WARNING: Codex temp redirect deferred for $repo_path" >&2
    done
  done
  shopt -u nullglob

  # Skills hand-linked into ~/.claude/skills from inside a repo checkout pin every
  # workspace to whichever checkout the link happens to name (often indirectly, via
  # the ~/fbsource convenience symlink) and duplicate the harness's own
  # ancestor-scoped discovery, which already finds them when cwd is in the owning
  # subtree. Match on the resolved path so the indirection does not hide them.
  shopt -s nullglob
  for dst in "$HOME"/.claude/skills/*; do
    [[ -L "$dst" ]] || continue
    skill_target="$(readlink -f "$dst")"
    if [[ "$skill_target" == */fbsource/* || "$skill_target" == */configerator/* ]]; then
      rm "$dst"
      echo "removed checkout-pinned skill link $dst -> $skill_target"
    fi
  done
  shopt -u nullglob
fi

# Ensure settings.json has the statusline command configured (preserving other settings)
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
if [[ ! -f "$CLAUDE_SETTINGS" ]]; then
  echo '{}' > "$CLAUDE_SETTINGS"
fi
tmp=$(jq --arg profile "$DOTFILES_PROFILE" '
  .permissions.defaultMode = "bypassPermissions" |
  .model = "claude-opus-5-5[1m]" |
  # Claude Code budgets the skill listing at
  #   skillListingBudgetFraction * context_tokens * chars_per_token(3)
  # and when the listing exceeds it, drops EVERY evictable description
  # rather than truncating -- leaving a bare name list with no trigger
  # text. The default 0.01 yields only 6,000 chars against a 200k
  # window, which the bundled skills alone overrun.
  #
  # Note the window is 1e6 only when the model id literally contains
  # "[1m]"; anything that strips that suffix (Omnigent passes
  # --model claude-opus-5-5) falls back to 200k. So size this for the
  # 200k case: measured listing is ~39,500 chars, needing >= 0.066.
  # 0.10 gives 60,000 chars, ~50% headroom for new skills.
  #
  # This is a cap, not a reservation: the real per-turn cost is the
  # listing itself (~39.5KB, ~13k tokens), unchanged by raising it.
  # Leave skillListingMaxDescChars at its 1536 default -- the longest
  # description today is 1135 (dataviz), so nothing is truncated.
  .skillListingBudgetFraction = 0.10 |
  del(.skillListingMaxDescChars) |
  # Run the Bash tool under bash rather than the login shell ($SHELL is zsh).
  # /bin/bash exists on every Linux and macOS host, so the value is stable
  # regardless of the PATH sync.sh runs under.
  .env |= ((. // {}) + {
    "DISABLE_AUTOUPDATER": "1",
    "MCP_TIMEOUT": "120000",
    "ENABLE_LSP_TOOL": "1",
    "CLAUDE_CODE_SHELL": "/bin/bash"
  }) |
  # Plugin installs, and so their enabledPlugins entries, belong to
  # agent_config/bootstrap-plugins. Earlier versions of this filter enabled
  # meta-lsp plugins from a claude-templates marketplace that work hosts no
  # longer have; strip those stale keys.
  .enabledPlugins |= ((. // {}) | with_entries(select(.key | endswith("@claude-templates") | not))) |
  # The Meta launcher preset idle_compact adds idle-compact, which compacts
  # an idle session on its own. A false here is a decline the launcher keeps
  # (3pai_tooling/launcher/claude/preset.rs); compaction stays manual.
  .enabledPlugins["idle-compact@agent-market"] = false |
  .statusLine = {"type": "command", "command": "~/.claude/statusline.sh"} |
  .hooks.PreToolUse = [
    {
      "matcher": "Edit|Write",
      "hooks": [
        {
          "type": "command",
          "command": "python3 ~/.claude/hooks/accept-source-controlled-edits.py"
        }
      ]
    },
    {
      "matcher": "Edit|Write",
      "hooks": [
        {
          "type": "command",
          "command": "python3 ~/.claude/hooks/snapshot-for-diff.py"
        }
      ]
    },
    {
      "matcher": "Bash|EnterWorktree|Agent|Task",
      "hooks": [
        {
          "type": "command",
          "command": "python3 ~/.claude/hooks/guardrails.py"
        }
      ]
    }
  ] |
  .hooks.PostToolUse = [
    {
      "matcher": "Edit|Write",
      "hooks": [
        {
          "type": "command",
          "command": "python3 ~/.claude/hooks/show-edit-diff.py"
        }
      ]
    }
  ] |
  .hooks.Stop = [
    {
      "hooks": [
        {
          "type": "command",
          "command": "[ -f ~/.claude/agent-manager/bin/agent-tracker.sh ] && cat | bash ~/.claude/agent-manager/bin/agent-tracker.sh done || cat > /dev/null",
          "timeout": 10
        }
      ]
    }
  ] |
  # Resume a turn that a 429 ended instead of waiting for a typed "continue".
  # StopFailure output is ignored, so the hook runs under asyncRewake: it waits
  # in the background and wakes Claude by exiting 2. Claude Code enforces
  # timeout on asyncRewake hooks, so it must outlast the longest backoff (240s).
  .hooks.StopFailure = [
    {
      "matcher": "rate_limit",
      "hooks": [
        {
          "type": "command",
          "command": "python3 ~/.claude/hooks/resume-after-rate-limit.py",
          "asyncRewake": true,
          "timeout": 600
        }
      ]
    }
  ] |
  .hooks.UserPromptSubmit = [
    {
      "hooks": [
        {
          "type": "command",
          "command": "[ -f ~/.claude/agent-manager/bin/agent-tracker.sh ] && cat | bash ~/.claude/agent-manager/bin/agent-tracker.sh active || cat > /dev/null",
          "timeout": 5
        }
      ]
    },
    {
      "hooks": [
        {
          "type": "command",
          "command": "bash ~/.claude/hooks/new-turn-diff.sh"
        }
      ]
    }
  ] |
  .hooks.SessionStart = [
    {
      "hooks": [
        {
          "type": "command",
          "command": "[ -f ~/.claude/agent-manager/bin/agent-tracker.sh ] && cat | bash ~/.claude/agent-manager/bin/agent-tracker.sh register || cat > /dev/null",
          "timeout": 10
        }
      ]
    },
    {
      "hooks": [
        {
          "type": "command",
          "command": "bash ~/.claude/hooks/nvim-session-id.sh",
          "timeout": 5
        }
      ]
    },
    # Ensure Skill descriptions are fully loaded again following compaction.
    # Compaction drops the skill listing; CLAUDE.md survives (re-loaded via
    # InstructionsLoaded, which matches "compact") but skills are not
    # re-announced. Directory-scoped skills recover on directory access;
    # user- and workspace-scoped ones (~/.claude/skills,
    # ~/checkoutN/.claude/skills) have no trigger and stay invisible for the
    # rest of the session. Gated to "compact" so a normal session start keeps
    # using the listing the harness supplies, and this costs nothing there.
    {
      "matcher": "compact",
      "hooks": [
        {
          "type": "command",
          "command": "bash ~/.claude/hooks/reload-skills-after-compact.sh",
          "timeout": 5
        }
      ]
    }
  ] |
  .hooks.Notification = [
    {
      "matcher": "permission_prompt|elicitation_dialog",
      "hooks": [
        {
          "type": "command",
          "command": "[ -f ~/.claude/agent-manager/bin/agent-tracker.sh ] && cat | bash ~/.claude/agent-manager/bin/agent-tracker.sh waiting || cat > /dev/null",
          "timeout": 5
        }
      ]
    }
  ] |
  .hooks.SessionEnd = [
    {
      "hooks": [
        {
          "type": "command",
          "command": "bash ~/.claude/hooks/cleanup-diff.sh"
        }
      ]
    }
  ] |
  # Worktrees Claude Code creates (EnterWorktree, isolation: "worktree") go
  # through wt, so they land in ~/wt/<name> like hand-made ones. Work only: wt
  # serves ~/checkout1/fbsource. The timeout covers a cold EdenFS checkout.
  if $profile == "work" then
    .hooks.WorktreeCreate = [
      {
        "hooks": [
          {
            "type": "command",
            "command": "bash ~/.claude/hooks/worktree-create.sh",
            "timeout": 600
          }
        ]
      }
    ] |
    .hooks.WorktreeRemove = [
      {
        "hooks": [
          {
            "type": "command",
            "command": "bash ~/.claude/hooks/worktree-remove.sh",
            "timeout": 600
          }
        ]
      }
    ]
  else
    del(.hooks.WorktreeCreate, .hooks.WorktreeRemove)
  end
' "$CLAUDE_SETTINGS") \
  && echo "$tmp" > "$CLAUDE_SETTINGS" \
  && echo "configured statusLine and hooks in $CLAUDE_SETTINGS"

# Codex
# Codex resolves its home as $CODEX_HOME, falling back to ~/.codex
# (codex-rs/utils/home-dir/src/lib.rs). Mirror that precedence so a machine
# that relocates CODEX_HOME is still configured, and so a set-but-missing
# CODEX_HOME gets created here rather than failing Codex's own startup check.
codex_home="${CODEX_HOME:-$HOME/.codex}"
# Omnigent native sessions redirect CODEX_HOME to an ephemeral per-session
# copy. Dotfiles reflection must update the canonical home that future native
# sessions copy from, not only the already-running session's private config.
case "$codex_home" in
  "$HOME"/.omnigent/codex-native/*/codex-home) codex_home="$HOME/.codex" ;;
esac
mkdir -p "$codex_home/rules" "$codex_home/skills"

# Parse and merge the portable template, managed MCPs, and local overrides.
# Abort on invalid TOML before later sync steps can touch the old config.
AGENT_CONFIG_DIR="$DOTFILES_DIR/agent_config" CODEX_HOME="$codex_home" \
  "$DOTFILES_DIR/agent_config/sync-mcps" codex --generate-config || exit 1



# Retired: same foreground-wait hook as on the Claude side, now an Omnigent
# policy. Codex never saw it under Omnigent anyway — that runs in a private
# CODEX_HOME which does not inherit this hooks.json. Strip our entry from the
# machine-local file without disturbing the ATC wiring this repo does not own,
# and never touch a hooks.json we cannot parse.
for retired_hook in "$codex_home"/hooks/no-foreground-wait.*; do
  if [[ -L "$retired_hook" ]]; then
    rm "$retired_hook"
    echo "removed retired hook $retired_hook"
  fi
done
python3 - "$codex_home/hooks.json" <<'PY' || exit 1
import json, os, sys, tempfile

path = sys.argv[1]
try:
    with open(path) as handle:
        config = json.load(handle)
except FileNotFoundError:
    sys.exit(0)
except (OSError, ValueError) as exc:
    print(f"ERROR: {path} is unreadable ({exc}); left alone", file=sys.stderr)
    sys.exit(1)

hooks = config.get("hooks") if isinstance(config, dict) else None
if not isinstance(hooks, dict):
    sys.exit(0)

def ours(entry):
    return isinstance(entry, dict) and any(
        "no-foreground-wait" in str((hook or {}).get("command", ""))
        for hook in entry.get("hooks", []) or []
    )

changed = False
for event, entries in list(hooks.items()):
    if not isinstance(entries, list):
        continue
    kept = [entry for entry in entries if not ours(entry)]
    if len(kept) != len(entries):
        hooks[event] = kept
        changed = True

if changed:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".hooks.json.")
    with os.fdopen(fd, "w") as handle:
        json.dump(config, handle, indent=2, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, path)
    print(f"removed retired hook entry from {path}")
PY

# $codex_home/rules is the exec-policy store: the loader keeps only entries
# whose extension is `rules` (codex-rs/core/src/exec_policy.rs), so the .md we
# used to link there was silently ignored rather than read as instructions.
codex_retired_rule="$codex_home/rules/global-development-preferences.md"
if [[ -L "$codex_retired_rule" ]]; then
  rm "$codex_retired_rule"
  echo "removed stale link $codex_retired_rule"
fi
# Pi (used directly and by Omnigent's gemini agent)
# Pi resolves its agent dir as $PI_CODING_AGENT_DIR, falling back to ~/.pi/agent.
# Map ephemeral Omnigent session dirs back to canonical ~/.pi/agent.
pi_agent_dir="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
case "$pi_agent_dir" in
  "$HOME"/.omnigent/pi-native/*|"$HOME"/.pi/omnigent_pi_*|/tmp/omnigent_pi_*|"${TMPDIR:-/tmp}"/omnigent_pi_*)
    pi_agent_dir="$HOME/.pi/agent"
    ;;
esac
mkdir -p "$pi_agent_dir/skills"

# Shared rules and work-profile Meta skills across Agent-Skills harnesses whose
# workspace walk stops at the repo root (Codex, Pi). Global skills already live
# once in ~/.agents/skills; each harness home only gets AGENTS.md (leaving
# AGENTS.override.md free as a local escape hatch), Meta skills on work hosts,
# and non-LSP CLI skills on work Linux.
for agent_root in "$codex_home" "$pi_agent_dir"; do
  link_one "$DOTFILES_DIR/agent_config/global-development-preferences.md" "$agent_root/AGENTS.md"
  if [[ "$DOTFILES_PROFILE" == work ]]; then
    link_skills_scoped "$agent_root/skills" meta
  else
    link_skills_scoped "$agent_root/skills" none
  fi
  sync_non_lsp_skills "$agent_root/skills"
done

# default.rules is machine-specific — managed by Codex itself

# Metacode
# Metacode's global config dir is OPENCODE_CONFIG_DIR, else <xdg-config>/opencode
# (packages/core/src/global.ts, via the xdg-basedir package — plain XDG on every
# platform, macOS included). Mirror that precedence so a relocated config dir is
# still configured.
opencode_config="${OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}"
mkdir -p "$opencode_config"

# Shared development rules are NOT linked here. Despite the documented opencode
# convention, Metacode does not read $opencode_config/AGENTS.md: asked to quote a
# rule from it, it answered NONE, and its startup banner stayed at "1 rule
# loaded". The link was therefore a no-op on every machine since it was added.
# sync-mcps wires the same canonical file into opencode.json's `instructions`
# list instead, which does load ("2 rules loaded").
opencode_retired_rule="$opencode_config/AGENTS.md"
if [[ -L "$opencode_retired_rule" ]]; then
  rm "$opencode_retired_rule"
  echo "removed stale link $opencode_retired_rule"
fi

# Skills are wired by sync-mcps below (Metacode loads them from
# opencode.json skills.paths, not from symlinks).

# Cross-agent MCP wiring: copies plugins/custom-mcps/mcps/*.json into each
# agent's native config (Claude settings.json, Codex config.toml, Metacode
# opencode.json). Replaces the meta-powertools bundle's MCPs that we dropped
# to reclaim skill-description budget. See agent_config/README.md.
AGENT_CONFIG_DIR="$DOTFILES_DIR/agent_config" "$DOTFILES_DIR/agent_config/sync-mcps" all || \
  echo "WARNING: agent_config/sync-mcps failed" >&2

# Omnigent: propagate the shared configuration (omnigent_config/config.shared.yaml,
# plus config.server.yaml on desktops and hub candidates) into this machine's live
# ~/.omnigent/config.yaml -- client preferences and the server's policies alike,
# since the hub unit and a desktop's managed local server both read that file.
# Every profile. Deep-merges only the declared keys, preserving machine-specific
# host:/server:/acp:. Self-skips before omnigent is installed (fresh bootstrap
# re-runs it from init.sh stage 2).
"$DOTFILES_DIR/bin/omnigent-config-ensure" ||
  echo "WARNING: omnigent-config-ensure failed (shared config not applied)" >&2

# Omnigent: report (never fix) a server running config older than the config on
# disk. The server reads config.yaml and the policy modules only at boot and there
# is no reload endpoint, so an edit to either sits inert until the next restart --
# with nothing anywhere to say so. Restarting belongs to init.sh, which gates on
# nothing running; this file only stages, so it warns and moves on. --package
# reports the same for an omnigent upgrade the server has not restarted onto,
# which nothing restarts automatically on the hub.
if [[ -x "$DOTFILES_DIR/bin/omnigent-server-config-stale" ]]; then
  if stale_detail="$("$DOTFILES_DIR/bin/omnigent-server-config-stale")"; then
    echo "WARNING: $stale_detail" >&2
    echo "         run init.sh (or bin/omnigent-agents-ensure) while sessions are idle to load it" >&2
  fi
  if stale_detail="$("$DOTFILES_DIR/bin/omnigent-server-config-stale" --package)"; then
    echo "WARNING: $stale_detail" >&2
  fi
fi

if [[ "$DOTFILES_PROFILE" == work ]]; then
  # Omnigent: make a managed Codex install (Meta's AI Gateway, mTLS, no auth.json)
  # read as logged in, so a codex-native session created with a first prompt does
  # not fail that turn against a thread that was about to start. Self-skips off
  # managed installs and never touches a real Codex login.
  "$DOTFILES_DIR/bin/omnigent-codex-login-ensure" ||
    echo "WARNING: omnigent-codex-login-ensure failed (codex-native first turns may fail)" >&2
fi

# Ghostty
mkdir -p "$HOME/.config/ghostty"
link_one "$DOTFILES_DIR/ghostty_config" "$HOME/.config/ghostty/config"

# macOS-only: Hammerspoon, AeroSpace, SketchyBar
if [[ "$(uname -s)" == "Darwin" ]]; then
  # Hammerspoon
  mkdir -p "$HOME/.hammerspoon"
  link_one "$DOTFILES_DIR/hammerspoon.lua" "$HOME/.hammerspoon/init.lua"

  # AeroSpace
  link_one "$DOTFILES_DIR/aerospace.toml" "$HOME/.aerospace.toml"

  # T3 Code windows' browser: Chrome's reserved shortcuts off T3 Code's.
  "$DOTFILES_DIR/bin-macos/t3-browser-shortcuts" ||
    echo "WARNING: t3-browser-shortcuts failed (T3 Code's Cmd+N and the like stay the browser's)" >&2
  # ... and its links into your Chrome, through t3code/link-forwarder.
  "$DOTFILES_DIR/bin-macos/t3-open-in-chrome" --install ||
    echo "WARNING: t3-open-in-chrome --install failed (links from T3 Code stay in its browser)" >&2

  # SketchyBar
  mkdir -p "$HOME/.config/sketchybar/plugins"
  link_one "$DOTFILES_DIR/sketchybar/sketchybarrc" "$HOME/.config/sketchybar/sketchybarrc"
  sync_link_dir "$DOTFILES_DIR/sketchybar/plugins" "$HOME/.config/sketchybar/plugins" "*"

  # Orchest plugin manifest. Generated rather than symlinked, like its Linux
  # counterpart: the workspace attribution is already declared by
  # bin-macos/workspaces, so it is derived from there instead of restated.
  # Replaces the symlink this used to install; the renderer writes a real file.
  mkdir -p "$HOME/Library/Application Support/@orchest/desktop"
  orchest_manifest="$HOME/Library/Application Support/@orchest/desktop/plugins.json"
  [[ -L "$orchest_manifest" ]] && rm -f "$orchest_manifest"
  "$DOTFILES_DIR/bin-macos/orchest-plugins-render" \
    "$DOTFILES_DIR/orchest_plugins.macos.json" \
    "$orchest_manifest" ||
    echo "WARNING: Orchest plugin manifest rendering failed" >&2

  # Launchd jobs. Plists are copied (not symlinked) — launchd's behavior
  # across system upgrades is more predictable when the file is
  # materialized. sync_launchd_plist only reloads a job when its plist
  # content actually changed.
  if [[ "$DOTFILES_PROFILE" == work && "$DOTFILES_SCOPE" == full ]]; then
    mkdir -p "$HOME/Library/LaunchAgents" \
             "$HOME/.local/state/omnigent-host" \
             "$HOME/.local/state/omnigent-tls" \
             "$HOME/.local/state/omnigent-tunnel" \
             "$HOME/.local/state/t3-local" \
             "$HOME/.local/state/omnigent-opencode"
    sync_launchd_plist "$DOTFILES_DIR/launchd/com.mkarrmann.omnigent-host.plist"
    sync_launchd_plist "$DOTFILES_DIR/launchd/com.mkarrmann.omnigent-tls.plist"
    # Owns OMNIGENT_PORT. Supervised rather than run from a Ghostty window
    # because `omnigent stop`/`omnigent update` kill whatever holds :6767.
    sync_launchd_plist "$DOTFILES_DIR/launchd/com.mkarrmann.omnigent-tunnel.plist"
    # The Mac's own T3 Code server, t3@local (bin/t3-ensure, docs/t3code-omnigent.md).
    sync_launchd_plist "$DOTFILES_DIR/launchd/com.mkarrmann.t3-local.plist"
    # T3 Code's Omnigent provider sessions between T3 Code's visits
    # (services/omnigent-opencode); bin/t3-ensure restarts it on code changes.
    sync_launchd_plist "$DOTFILES_DIR/launchd/com.mkarrmann.omnigent-opencode.plist"
    # The Omnigent server moved to the HUB devserver (systemd omnigent-server).
    # Retire the old Mac-local server job so it can't bind :6767 and collide with
    # the local failover proxy that exposes the HUB server on Mac localhost.
    retire_launchd_plist "com.mkarrmann.omnigent-server"
    # ACP-broker and its persistence-server are deprecated (superseded by
    # omnigent). Retire the old Mac-local jobs on sync.
    retire_launchd_plist "com.mkarrmann.acp-broker"
    retire_launchd_plist "com.mkarrmann.persistence-server"
  fi
fi

# The editor's own daemons, on every work Linux machine, OnDemands in the config
# scope included: per-workspace headless nvims (nvs@) and the control port the
# Mac asks for new ones on (nvs-control.socket, bin/nvs-control). Staged and
# enabled for boot only, like every unit here: the Mac's tunnel starts the
# socket when it connects (bin-macos/nvs-tunnels --range), and bin/nvs-ensure
# starts each nvim when it is asked for one.
if [[ "$DOTFILES_PROFILE" == work && "$(uname -s)" == "Linux" ]] && command -v systemctl &>/dev/null; then
  mkdir -p "$HOME/.config/systemd/user" "$HOME/.local/state/nvim-sessions"
  for unit_name in nvs@.service nvs-control.socket nvs-control@.service; do
    link_one "$DOTFILES_DIR/systemd/$unit_name" "$HOME/.config/systemd/user/$unit_name"
  done
  systemctl --user daemon-reload 2>/dev/null || true
  systemctl --user enable nvs-control.socket &>/dev/null ||
    echo "WARNING: failed to enable nvs-control.socket (try: systemctl --user status nvs-control.socket)" >&2
fi

# Linux-only: systemd --user units. Linger is expected to be enabled
# (`loginctl enable-linger`) so these survive logout and start at boot.
#
# This section only STAGES units: it links the unit files, reloads the systemd
# manager (which does NOT restart running services), pre-creates state dirs,
# writes the environment file, and enables units so they start at boot. It does
# NOT restart, reconcile, remount, or otherwise disturb anything already
# running — that live convergence belongs to init.sh and the reconcile timer.
if [[ "$DOTFILES_PROFILE" == work && "$DOTFILES_SCOPE" == full && "$(uname -s)" == "Linux" ]] && command -v systemctl &>/dev/null; then
  # Switching back from desktop restores only our own alternate units.
  for unit_name in omnigent-host.service omnigent-watcher.service; do
    profile_unit="$HOME/.config/systemd/user/$unit_name"
    if [[ -L "$profile_unit" && "$(readlink -f "$profile_unit")" == "$DOTFILES_DIR/systemd/desktop/$unit_name" ]]; then
      ln -sfn "$DOTFILES_DIR/systemd/$unit_name" "$profile_unit"
    fi
  done
  sync_link_dir "$DOTFILES_DIR/systemd" "$HOME/.config/systemd/user" "*.service"
  sync_link_dir "$DOTFILES_DIR/systemd" "$HOME/.config/systemd/user" "*.timer"
  sync_link_dir "$DOTFILES_DIR/systemd" "$HOME/.config/systemd/user" "*.slice"
  # Hub ownership is dynamic. Only the reconcile timer starts at boot; it
  # starts hub units on the owner and an SSH client tunnel everywhere else.
  for unit_name in omnigent-server.service \
      omnigent-prodnet.service \
      omnigent-client-proxy.service \
      omnigent-google-chat.service \
      omnigent-watcher.service \
      omnigent-snapshot.timer; do
    rm -f "$HOME/.config/systemd/user/default.target.wants/$unit_name" \
          "$HOME/.config/systemd/user/timers.target.wants/$unit_name"
  done
  # daemon-reload loads new/edited unit files into the manager. It does NOT
  # restart running services — they keep their current ExecStart until their
  # next natural restart, which is exactly the safe staging we want here.
  systemctl --user daemon-reload 2>/dev/null || true

  # Pre-create state dirs: systemd opens StandardOutput=append: BEFORE creating
  # StateDirectory=, so a unit's very first start fails 209/STDOUT if the dir is
  # absent. Creating them up front makes first start idempotent. The list is
  # read from the units themselves: a hand-kept list missed nvim-sessions, and
  # every nvs@ unit on a fresh devserver crash-looped on 209 as a result.
  grep -ho 'append:%S/[^/]*/' "$DOTFILES_DIR"/systemd/*.service | sed 's|^append:%S/||; s|/$||' | sort -u |
    while IFS= read -r state_dir; do
      mkdir -p "$HOME/.local/state/$state_dir"
    done

  # Omnigent env for systemd --user units (nvs@ nvim and omnigent-host). Every
  # client uses loopback: the owner reaches the server directly and other Linux
  # hosts use omnigent-client-proxy's SSH forward. environment.d is read by the user manager at start.
  # Takes full effect after the next relogin / `systemctl --user daemon-reexec`.
  #
  # TIKTOKEN_CACHE_DIR points at the vendored BPE blob — tiktoken's download
  # host does not resolve here, so Omnigent's count_tokens() fails without it
  # (see omnigent_config/tiktoken-cache/README.md).
  mkdir -p "$HOME/.config/environment.d"
  {
    printf 'TIKTOKEN_CACHE_DIR=%s\n' "$DOTFILES_DIR/omnigent_config/tiktoken-cache"
    # Pin litellm to its bundled offline cost map; the github refresh it tries on
    # import cannot resolve here (see bin/omnigent-version-ensure).
    printf 'LITELLM_LOCAL_MODEL_COST_MAP=True\n'
    if [[ -x "$HOME/bin/omnigent-server-url" ]]; then
      printf 'OMNIGENT_URL=%s\n' "$("$HOME/bin/omnigent-server-url" 2>/dev/null || echo http://127.0.0.1:6767)"
    fi
  } > "$HOME/.config/environment.d/omnigent.conf"

  shopt -s nullglob
  for unit_src in "$DOTFILES_DIR"/systemd/*.service; do
    unit_name="$(basename "$unit_src")"
    # Template units (foo@.service) can't be enabled without an instance —
    # their instances are managed declaratively below from a per-host config.
    [[ "$unit_name" == *@.service ]] && continue
    # Timer activation owns this oneshot; starting it during every dotfiles
    # reconciliation would create an unnecessary extra archive.
    case "$unit_name" in
      omnigent-server.service|omnigent-prodnet.service|omnigent-client-proxy.service|omnigent-google-chat.service|omnigent-watcher.service|omnigent-snapshot.service|omnigent-hub-reconcile.service|omnigent-logrotate.service|metamate-skills-sync.service)
        continue
        ;;
    esac
    # enable --now wires the unit for boot and starts it if stopped; it does
    # NOT restart a unit that is already running.
    if systemctl --user enable --now "$unit_name" &>/dev/null; then
      echo "enabled $unit_name"
    else
      echo "WARNING: failed to enable $unit_name (try: systemctl --user status $unit_name)" >&2
    fi
  done
  shopt -u nullglob

  # The retry timer runs everywhere. It enables hub-only services on the active
  # owner and maintains the loopback SSH tunnel on every other devserver. This
  # only enables the timer (idempotent); the actual reconciliation it drives
  # runs on its own schedule and is triggered eagerly by init.sh.
  systemctl --user enable --now omnigent-hub-reconcile.timer 2>/dev/null \
    || echo "WARNING: failed to enable omnigent-hub-reconcile.timer" >&2

  # Dotfiles skills into Metamate 3; the service itself runs on the primary hub only.
  systemctl --user enable --now metamate-skills-sync.timer 2>/dev/null \
    || echo "WARNING: failed to enable metamate-skills-sync.timer" >&2

  # Log rotation runs everywhere, not just on the hub: systemd never rotates a
  # StandardOutput=append: file, and a demoted hub keeps whatever it had.
  systemctl --user enable --now omnigent-logrotate.timer 2>/dev/null \
    || echo "WARNING: failed to enable omnigent-logrotate.timer" >&2
fi

if [[ "$DOTFILES_PROFILE" == desktop && "$DOTFILES_SCOPE" == full ]]; then
  "$DOTFILES_DIR/bin/omnigent-desktop-ensure" --stage ||
    echo "WARNING: desktop Omnigent service staging failed" >&2
fi

if [[ "$DOTFILES_PROFILE" == desktop && "$DOTFILES_SCOPE" == full && "$(uname -s)" == Linux ]]; then
  # Memory-capped slice for workspace terminals; see the comment in the file.
  # Staged only: systemd loads it the first time app-scope launches into it.
  mkdir -p "$HOME/.config/systemd/user"
  link_one "$DOTFILES_DIR/systemd/desktop/app-terminals.slice" \
    "$HOME/.config/systemd/user/app-terminals.slice"
  # The desktop's one T3 Code server, t3@desktop; see bin/t3-ensure. Staged only, with no
  # daemon-reload: t3-ensure's `systemctl --user enable` reads the unit from
  # disk and reloads the manager itself before --now starts the instance.
  link_one "$DOTFILES_DIR/systemd/t3@.service" "$HOME/.config/systemd/user/t3@.service"
  # Its Omnigent provider's daemon, which t3-ensure enables the same way.
  link_one "$DOTFILES_DIR/systemd/omnigent-opencode.service" "$HOME/.config/systemd/user/omnigent-opencode.service"
  mkdir -p "$HOME/.local/state/omnigent-opencode"

  # Launcher override for the packaged GUI; see the comment in the file.
  mkdir -p "$HOME/.local/share/applications"
  link_one "$DOTFILES_DIR/omnigent_config/omnigent-desktop-electron.desktop" \
    "$HOME/.local/share/applications/omnigent-desktop-electron.desktop"
  command -v update-desktop-database >/dev/null 2>&1 &&
    update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true

  # Orchest plugin manifest. Generated rather than symlinked like the macOS
  # one: the Omnigent bridge attributes a session to a workspace by its cwd,
  # and that mapping is already declared by the sway layout table, so it is
  # derived from there instead of restated here.
  "$DOTFILES_DIR/bin-linux/orchest-plugins-render" \
    "$DOTFILES_DIR/orchest_plugins.linux.json" \
    "$HOME/.config/@orchest/desktop/plugins.json" ||
    echo "WARNING: Orchest plugin manifest rendering failed" >&2
fi

# Nori
mkdir -p "$HOME/.nori/cli"

nori_config="$HOME/.nori/cli/config.toml"
nori_existed=$([[ -f "$nori_config" ]] && echo true || echo false)
sed "s|__HOME__|$HOME|g" "$DOTFILES_DIR/nori_config/config.toml" > "$nori_config"
if [[ -f "$HOME/.nori/cli/config.local.toml" ]]; then
  echo "" >> "$nori_config"
  cat "$HOME/.nori/cli/config.local.toml" >> "$nori_config"
fi
if $nori_existed; then
  echo "updated $nori_config"
else
  echo "generated $nori_config"
fi

if [[ ${#SKILL_ISSUES[@]} -gt 0 ]]; then
  {
    echo ""
    echo "SKILL PROBLEMS (${#SKILL_ISSUES[@]}):"
    for f in "${SKILL_ISSUES[@]}"; do
      echo "  $f"
    done
  } >&2
fi

# Shadows are silent by nature: the dotfiles copy still exists and still looks
# authoritative, so without this report an edit there can go nowhere for months.
if [[ ${#CONFLICTS[@]} -gt 0 ]]; then
  {
    echo ""
    echo "SHADOWED (${#CONFLICTS[@]}) — destination is not the dotfiles symlink, so the"
    echo "dotfiles copy is NOT what gets loaded and edits to it have no effect:"
    for f in "${CONFLICTS[@]}"; do
      echo "  $f"
    done
    echo ""
    echo "To resolve an [identical] entry:  rm <dest> && ./sync.sh"
    echo "For [CONTENT DIFFERS], copy anything worth keeping into the dotfiles source first."
  } >&2
fi
