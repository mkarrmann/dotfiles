# Meta Workspace

Rules for working inside a Meta workspace root — a directory holding `fbsource/`
and `configerator/` side by side. `sync.sh` symlinks this file to
`<workspace>/CLAUDE.md` and `<workspace>/AGENTS.md`, so it is present only on
machines that actually have a checkout and absent everywhere else.

- Each `~/checkoutN/` is a workspace root containing `fbsource/` and `configerator/` side by side (`~/checkout1/{fbsource,configerator}`, `~/checkout2/{fbsource,configerator}`, etc.). Editor and agent sessions normally start at the workspace root, not inside either repository.
- Derive sibling repository paths from the current workspace root. NEVER hardcode a specific `~/checkoutN`, and never assume a bare `~/configerator` or `~/fbsource`.
- Treat `~/checkoutN` as a workspace container, not a source-control or build root. For repository-specific commands such as `sl`, `jf`, `arc`, `buck`, and unscoped file discovery, explicitly use the repository implied by the task or current file by changing that command's working directory or passing a repository path. Do not change the session's global working directory merely to run a command.
- Confirm the process working directory before accessing checkout-specific files. If it identifies a workspace but not an active repository, use the task and current file to select `fbsource` or `configerator`; ask if the choice is materially ambiguous. If it does not identify a checkout, recover the editor/session workspace or ask rather than guessing.
- Sessions start here, above the repositories, so no harness loads fbsource's own instructions on its own. At the start of the session, read `fbsource/AGENTS.md` and follow it for all work in fbsource.
- File paths you write for me (links, `path:line` references) must resolve from the workspace root: `fbsource/fbcode/...` and `configerator/source/...`, or absolute. Never a bare `fbcode/...` or `source/...`; whatever renders your answer resolves relative paths against the session's working directory, the workspace root, and finds nothing there.
- `meta-rg` content searches may use explicit paths such as `fbsource/fbcode/...` or `configerator/source/...` from the workspace root. Run unscoped filename discovery (`meta-rg --files ...`) from the selected repository root so its search scope is unambiguous and efficient.

## Where work happens

- Do all work — edits, builds, tests, commits, package builds — in this workspace's own `fbsource/` and `configerator/`. If the task needs a different base revision, commit or rebase here, or move this checkout (`sl goto`) when that is safe for its working copy and any open editor; use your judgement.
- Other workspaces (`~/checkout2`, `~/checkout3`, …) belong to other sessions. Don't use them unless I ask.
- When a task genuinely needs its own working copy — parallel work that would clobber this checkout, or a different revision you can't move this checkout to — you may create one with `wt add <label>` (`--from <checkout>` starts it from a checkout other than checkout1) without asking. Say so when you do. It puts the worktree under `~/wt/`, where it is cheap:
  - Buck: the worktree joins the machine's shared daemon; its first build downloads cached outputs into its own `buck-out` (about a minute and ~10 GB for `fb_presto_cpp:main` at a revision someone has built).
  - Maven: `~/.localrc` gives it its own `$BUILD_ROOT/presto-trunk-<label>`, `presto-facebook-trunk-<label>` and `m2-repo-<label>`; `mpi`/`mfi` restore unchanged modules from the shared build cache and `dedupe-builds` makes the installed copies share disk.
- When the task is done, remove what you created: `wt rm <label>` (it also cleans the worktree's `buck-out`), then its `$BUILD_ROOT/*-<label>` and `m2-repo-<label>` directories.
- Everything else still needs my approval (see "New working copies and build environments" in the global preferences): `sl worktree add` outside `wt`, Claude Code's `EnterWorktree` or `isolation: "worktree"`, `eden clone`, `fbclone`, `buck2 --isolation-dir`, and new machines. A worktree outside `~/wt` falls back to checkout1's build roots and `~/.m2` and overwrites checkout1's build output. Past incidents: extra isolation daemons pushed swap to 128/128 GB, and leftover build directories filled the 1.6 TB root disk.
- Claude Code's worktree tools go through `wt` anyway: a `WorktreeCreate` hook runs `wt add <name> --snapshot --from <this session's checkout>`.
- Omnigent-hosted sessions refuse the commands that still need approval the first time, as a reminder (policy `no_new_environments` in `omnigent_config/policy_modules/`). Prefix the command with `OMNIGENT_NEW_ENV_APPROVED=1` only after I have explicitly approved that environment.
