# agy empty-composer validation — live evidence (2026-12-08)

Change under test: agy (Antigravity CLI) composer detection in `bin/fm-composer-lib.sh`
so away/quiet daemon injection unblocks on an empty agy composer, with the
1.5.26 busy-row safety fix in `bin/fm-busy-lib.sh` / `FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT`
and the agy doorbell-glyph hold in `bin/fm-task-inbox-lib.sh`.

## How it was driven

Real `agy 1.5.26` TUI on a throwaway lab:

* `LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")` + `bin/fm-lab-home.sh create "$LAB"`
* private tmux socket dir from `bin/fm-lab-home.sh tmux-dir`, session `agy`
  (`tmux -L fm-lab ... -x 200 -y 50`), agy's HOME pointed at `$LAB/home` (disposable
  copy of the login's `~/.gemini` credentials) so no user-level agy config was
  touched; the real `~/.gemini` trust store was never modified.
* firstmate functions were sourced in the run worktree and pointed at that socket
  with a `tmux` wrapper (`-L fm-lab`) plus `TMUX_TMPDIR`; `FM_HOME="$LAB"`.
* the lab (home + private tmux server) was torn down in the same turn.

`drive-agy.sh` prints identity/composer/busy verdicts, drives `inject_msg`
(the away daemon's real injection function, with the lab's `.afk` flag active),
and checks `fm_task_inbox_composer_holds`. `poll-midturn.sh` / `poll-generic.sh`
sample the verdict timeline through a live turn.

## Artifacts

* `01-idle-pane.{plain,ansi}` — real idle 1.5.26 pane (placeholder row).
* `02-working-pane.{plain,ansi}` — real mid-turn pane: `⣯ Running command...`,
  empty-looking `>` between the rules.
* `03-draft-pane.{plain,ansi}` — a draft typed into the real composer.
* `04-doorbell-stuck-pane.ansi` — the doorbell line stuck in the real composer.
* `05-pi-separated-capture.plain` — real tmux capture of a pi-shaped separated
  composer used for the extractor regression check.
* `06-midturn-poll.{tsv,summary}` — 0.4 s sampling across a real `sleep 45` turn.
* `08-nomarker-midturn.{plain,ansi}` — mid-turn frame with no spinner row
  (`Waiting for sleep 60 to finish.`), verdict `unknown`, injection deferred.
* `10-postcrowded-pane.plain` — pane back at the idle `>` after the turn.
* `11-verdict-transcript.log` — replay of the captured real screens through the
  product classifier, plus base-vs-head (`unknown` → `empty`) on the same capture.
* `test-*.log` — the change's own targeted suites.

## Observed

* idle: `fm_tmux_composer_identity` = `agy<TAB>idle`, composer = `empty`,
  `inject_msg` delivered (verdict `empty`) and agy started a turn.
* mid-turn (spinner present): identity `agy working`, composer `unknown`,
  `pane_is_busy` busy, `inject_msg` deferred.
* mid-turn (no spinner, tool-wait frame): identity `agy idle`, composer
  `unknown`/`pending`, `inject_msg` deferred with the composer reason.
* draft typed: composer `pending`, `inject_msg` deferred ("unsubmitted text").
* after the turn: composer `empty` again.
* doorbell line stuck with agy's `>` glyph: `fm_task_inbox_composer_holds` = yes
  for its own line, no for a different line.
* pi-shaped separated capture: extractor returns `$ make deploy` unchanged.
* base a4a794a on the same idle capture: `unknown`; head: `empty`.

Transparency note: replaying `02-working-pane.plain` (the spinner frame) through the
classifier with an artificially `agy\tidle` identity returns `empty`; the live read
of that same frame returned `unknown` because the busy row makes the identity
`agy working`. The identity gate is what defers that frame, which is what
`docs/verification/agy.md`'s composer section states and what `06-midturn-poll`
shows live (identity `agy working` for every spinner sample, `unknown` for every
mid-turn sample).

Note: the lab account's AI credits ran out near the end of the run (agy printed a
credit error and a feedback survey), so no further turn-based checks were driven
after that point. All recorded scenarios above completed before it.
