# agy empty-composer live validation (round 2)

Environment: real Antigravity CLI `agy 1.5.26` TUI on a private tmux socket
inside a disposable marked lab home, disposable `HOME` carrying only a copy of
the operator's agy auth files. Worktree `cdb77b92` (the change under test).
The lab was torn down in the same evidence turn; the operator tmux/Herdr state
and real agy config were not touched.

What was driven through the product:

1. **Idle** real agy composer: `fm_tmux_composer_identity` -> `agy<TAB>idle`,
   `fm_tmux_composer_state` -> `empty`. The vendor placeholder
   `> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)` is
   present between the rules.
2. **Typed draft** in the same composer: state -> `pending`.
3. **Doorbell hold**: the exact doorbell line typed without Enter is held
   (`fm_task_inbox_composer_holds` -> yes) while an unrelated draft is not
   (-> no), despite agy drawing `> ` ahead of the text.
4. **Away injection (intent)**: with the composer empty and afk active,
   `inject_msg` from `bin/fm-supervise-daemon.sh` delivered the away-supervisor
   envelope into the real agy pane (rc=0). The same function then deferred on
   the immediately following mid-turn check (`supervisor pane busy`).
5. **Mid-turn safety (round-1 failure)**: a real Bash `sleep 25` turn showed
   the 1.5.26 pinned spinner rows (`Working...`, `Running command... Ns`);
   identity read `agy<TAB>working`, composer read `unknown`, and the agy
   busy-row match fired. A second `inject_msg` during the turn deferred.
6. **Adversarial race**: 60 consecutive `inject_msg` calls across a real
   `sleep 30` turn and the Working -> Running command transition were all
   deferred; none was delivered mid-turn.
7. **Non-agy separated owner**: a real tmux pane running with comm `pi` showing
   `$ make deploy` / `> quoted markdown` between rules extracts as
   `$ make deploy > quoted markdown` (glyph-leading typed text preserved).

Residual observation: in the long-turn sampling one intermediate read landed on
the Working -> Running command redraw and saw the composer as `empty` for that
one capture; the very next capture was `unknown` again, and the actual
`inject_msg` guard deferred on all 60 adversarial attempts. This is a
frame-level vendor redraw gap, not the sustained mid-turn `empty` that failed
round 1. No away injection was authorized by the product in any attempt.
