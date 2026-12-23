---
name: session-review
description: >-
  How Matt reviews a Metamate chat's diffs in Neovim: he presses alt-e on the
  chat, and the diffs it submitted open checked out, one commit at a time. Use
  when he wants to review, look at, or walk through your diffs, commits or stack
  in Neovim (nvim), mentions alt-e, or says it opened the wrong thing or failed;
  when you tell him work is ready to review; and when a message starts with
  "Review comment from Neovim" or "N review comments from Neovim". Trigger
  keywords: alt-e, review in neovim, review the diffs, open in nvim, review
  worktree, review comments from Neovim, session-review, nvs-open.
---

# Reviewing a chat's diffs in Neovim

Matt focuses the chat's window on his Mac and presses `alt-e`. The diffs this
chat submitted open in Neovim as a review tab: the stack in a panel on the left,
a side-by-side diff on the right. Moving to a diff checks out its commit, so
language servers, builds and edits see the code he is reading.

## When he wants to review your work

1. **Submit it first, as drafts.** `alt-e` finds diffs through Metamate's record
   of what this chat submitted, and shows those still open on Phabricator.
   Commits that were never submitted appear only when they are under a submitted
   one.
2. **Tell him to press `alt-e` on this chat.** Nothing needs setting up: do not
   make a worktree, a symlink or a new thread for it. The first press takes
   several seconds, to make the checkout.
3. After you amend or rebase, **resubmit**, then tell him to press `alt-e` again
   (or `r` in the panel). It moves to the new versions and keeps his place.
4. If the chat has several stacks, it opens the one he was last reviewing, else
   the newest. The panel lists the others, and marks newer ones.

A chat running in a real checkout opens that checkout instead, with its changed
files in the quickfix list. So does a chat that has submitted nothing, if its
folder exists. A forked chat has a review of its own.

## When his comments arrive

`<leader>hC` sends them to the chat as one message from him. Each names the diff,
file, line and the commit he was reading, and quotes the code.

- Find the code by the quoted lines: the commit may be older than your latest.
- Answer a question with an answer, not a code change.
- After fixing something, resubmit and say which comments are done.

On someone else's diff his comments become Phabricator drafts instead, and do not
come here.

## Keys

| Key                        | Action                                                                                             |
| -------------------------- | -------------------------------------------------------------------------------------------------- |
| `]d` / `[d`                | Check out and show the next/previous diff                                                          |
| `]f` / `[f`                | Next/previous file                                                                                 |
| `]v` / `[v`                | Mark the file viewed and go on to the next / unmark it. A mark lasts until its changed lines change |
| `<leader>hc`               | Comment on the line or selection, or edit the comment there                                        |
| `<leader>hC`               | Send the comments                                                                                  |
| panel: `<CR>` `gx` `r` `?` | Go to what is on the line, open on Phabricator, look for new versions, show the keys               |

An uncommitted edit that a checkout would overwrite stops the move and is kept.

## The review checkout is his

It is `~/wt/review-<first 8 of the chat id>/{fbsource,configerator}` on CCO, or on
FTW if this chat attached FTW and not CCO, or attached it first. Do not work in it or move it; build and
amend in your own checkout. `~/bin/wks done review-<id>` removes it, when he asks.

## When it does not work

- On the Mac, `alt-e` says why in a dialog or in the new terminal; its log is
  `~/.local/state/nvs-open/log`.
- On the devserver, `~/dotfiles/bin/session-review load <chat id>` prints what
  would be shown, or the reason there is nothing to show. It can make the
  checkout, but does not touch Neovim.
- Only fbsource and configerator diffs can be checked out.

Code: `~/dotfiles/bin-macos/nvs-open` (the key), `bin/nvs-control` (its request
to the devserver), `bin/session-review`, `nvim/lua/lib/session-review.lua`.
