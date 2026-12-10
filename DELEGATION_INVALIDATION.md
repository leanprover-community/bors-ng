# Delegation Path Invalidation

When a reviewer delegates approval rights on a pull request (`bors d=...`),
they are trusting another user to approve *that PR as it stands*. If the PR
later grows to touch sensitive files, that trust may no longer be warranted.

The `[delegation]` section in `bors.toml` lets a project bound what a delegation
covers, revoking it automatically when new author work strays outside that
boundary. Two complementary keys control it:

- **`restrict_to_paths`** (allow-list / whitelist): the delegation covers
  **only** changes within these paths; touching anything else revokes it.
  Unset means "no scope restriction" — never "nothing is delegable."
- **`invalidate_on_paths`** (deny-list / blacklist): these paths are sensitive
  and always revoke, **even when they fall inside** `restrict_to_paths`.

```toml
[delegation]
restrict_to_paths = ["src/**", "tests/**"]
invalidate_on_paths = ["src/crypto.rs", ".github/**"]
```

This document explains how that mechanism decides what changed, the GitHub API
limits that complicate it, the fail-safe policy chosen at those limits, and the
reasoning behind the user-facing messages. The implementation lives in
`lib/worker/delegation_invalidator.ex`, with supporting GitHub calls in
`lib/github/github/server.ex` and the merge-time gate in `lib/web/command.ex`.

## Status

All of the behavior described below is implemented, with one deliberate
omission: the proactive large-PR heads-up at delegation time was dropped (see
"User-facing messages"). Truncation is detected in the invalidator against the
documented file caps rather than via a dedicated GitHub-client signal.

## Goal and security direction

The control exists to stop a sensitive change from merging under stale trust.
Its guiding rule is therefore asymmetric:

> **Prefer over-revoking to under-revoking.** A wrongly revoked delegation
> costs a re-issue (`bors d=...` again). A wrongly *retained* delegation can
> let a sensitive change merge unreviewed. The first is annoying; the second
> defeats the feature.

Every ambiguous case below is resolved in the over-revoke direction.

## The two comparisons

bors must isolate **new author work since the delegation was issued** — and
*only* that. It does so by intersecting two GitHub compares (both use the
three-dot `base...head` form, which is relative to the merge base):

```
delta    = files in compare(delegated_at_commit, current_head)
pr_diff  = files in compare(base_branch,        current_head)
relevant = delta ∩ pr_diff
```

- **`delta`** is everything that changed since the delegation commit. This is
  the security signal — but it is too broad on its own, because clicking
  GitHub's **"Update branch"** button merges the base branch into the PR and
  also fires the `synchronize` webhook. Those base-merge files land in `delta`
  even though the author did not write them.

- **`pr_diff`** is the author's net contribution to the PR (three-dot, so
  base-only content is excluded). Its sole job is to be a **noise filter**: a
  file that entered `delta` purely via a base-merge will *not* appear in
  `pr_diff`, so the intersection drops it.

`relevant` is thus "changed since delegation **and** genuinely authored in this
PR." A delegation is invalidated when any path in `relevant` is **unacceptable**
under the rule in [Deciding what's acceptable](#deciding-whats-acceptable).

Worked example with `invalidate_on_paths = ["Cargo.lock"]`:

| Scenario | `delta` | `pr_diff` | `relevant` | Revoke? |
|----------|---------|-----------|------------|---------|
| Author clicks "Update branch", pulling master's `Cargo.lock` | `{Cargo.lock}` | `{src/foo.rs}` (Cargo.lock now matches master) | `{}` | No ✅ |
| Author edits `Cargo.lock` after delegation | `{Cargo.lock}` | `{src/foo.rs, Cargo.lock}` | `{Cargo.lock}` | Yes ✅ |

Because `pr_diff` is *only* a filter, losing it (e.g. to truncation) can only
cause us to keep noise we should have dropped — it never hides a real authored
change. That asymmetry drives the truncation policy below.

### bors.toml provenance

`bors.toml` is read from the PR's **base** branch (`patch.into_branch`), never
the head. A PR cannot disable invalidation by editing its own copy of the
config; a change to the `[delegation]` options only takes effect once it is
merged into that base branch. This is also self-consistent: the branch the
config is read from is the same branch a delegated `r+` would merge into, so the
only person who can weaken a branch's delegation rules is someone who can already
push to that branch.

That argument is about who writes a branch's rules. Which branch's rules
apply is another matter: GitHub lets a pull request's author change its base
to any branch of the repository, and bors stores the base it is given
(`Syncer.sync_patch/2`). The rules are per-base-branch and can differ between
branches, and a branch cut before the `[delegation]` table was added has none.

So **a delegation is for the pull request into the base it had, and a change
of base by a person ends it**, like a draft or a close (see
[below](#on-close-convert-to-draft-or-a-change-of-base-full-wipe)). The
delegation is never re-evaluated under another branch's options.

## Deciding what's acceptable

Each path in `relevant` is classified against the two configured lists. The
allow-list scopes what the delegation covers; the deny-list carves sensitive
exceptions *out* of that scope. Precedence is **blacklist > whitelist >
default**:

> A path is **acceptable** iff
> `(restrict_to_paths unset OR path ∈ restrict_to_paths) AND path ∉ invalidate_on_paths`.

A delegation is revoked when any path in `relevant` is unacceptable. With
`restrict_to_paths = ["src/**"]` and `invalidate_on_paths = ["src/crypto.rs"]`:

| Changed file | In allow-list? | In deny-list? | Verdict |
|--------------|----------------|---------------|---------|
| `src/foo.rs` | ✅ | ❌ | acceptable |
| `src/crypto.rs` | ✅ | ✅ | **revoke** — deny-list overrides |
| `docs/readme.md` | ❌ | — | **revoke** — outside the delegated scope |

The two lists only interact *inside* the allow-list, where the deny-list is the
tiebreaker; everywhere else they agree. A deny-list entry that already lies
outside the allow-list is harmless but redundant (a candidate for the bors-try
lint to flag). An empty or unset allow-list imposes no scope restriction, so a
deny-list-only config behaves exactly as it does today.

## When invalidation runs

### On push — `synchronize` webhook (fail-open, self-healing)

The invalidator runs fire-and-forget from the `synchronize` handler in
`lib/web/controllers/webhook_controller.ex`, after `patch.commit` is updated to
the new head. Each run re-derives `delta` from the *fixed* `delegated_at_commit`
to the *current* head, so it is stateless across pushes:

- **Self-healing.** A dropped or failed `synchronize` (webhook delivery
  failure, node restart, transient API error) is recovered by the next push,
  which re-scans the entire range from the delegation point.
- **Fail-open.** A push cannot be blocked, so an API error here is logged and
  skipped rather than treated as a revocation trigger. Recovery relies on a
  later push or the merge-time gate.

### On approval — merge-time gate (fail-closed backstop)

The `synchronize` path can fail open at the worst moment: an unverified push
immediately followed by `bors r+`. The merge-time gate closes this. At the
`r+` authorization point in `lib/web/command.ex`, a **synchronous** check runs
before the delegation permission is honored.

It only ever needs to validate `patch.commit` as the command read it, because
the batcher queues and merges nothing else. The approval reaches the batcher
with that head (`Batcher.reviewed/7`), and a patch pushed to while the gate
called GitHub is not queued: the push's cancel finds nothing to cancel, so the
batcher compares the heads itself. At staging (`lib/worker/batcher.ex`) it
fetches the live PR and treats `pr.head_sha != patch.commit` as a `:race`,
dropping the patch rather than merging a moved head. So if the head advances
after approval, the batcher refuses it and the new head goes through its own
`synchronize`.

The gate passes someone it finds no delegation to check, since a reviewer
needs none. So once it has answered, the command checks the commenter's
permission a second time (`merge_denied?/2` in `lib/web/command.ex`): a
delegation that went while the gate was calling GitHub, or between the first
check and the gate's own read, leaves its holder with no standing, and the
approval is denied.

Unlike the push path, the merge gate **fails closed**: if it cannot verify the
change is clean, it denies the approval (see the policy below). That starts
with the configuration. The gate reads the base branch's `bors.toml` with
`GetBorsToml.get_strict/2`, which tells a file GitHub would not give apart
from one that is not there, and denies when it cannot be read or does not
parse: it may have path lists. A base branch with no `bors.toml` at all has
no `[delegation]` table, and restricts nothing. The push path reads it with
`GetBorsToml.get/2`, and fails open on the same failure.

Because it fails closed, a *transient* GitHub error is not free here: when the
delta compare can't complete, `classify_delegation/6` returns `:unverifiable`
and the gate denies the `r+`, forcing the approver to re-issue it. To keep a
brief API blip from surfacing as a spurious denial, `:get_pr_compare` is on the
**long retry budget** in `lib/github/github.ex` (`max_retry_elapsed_ms/1`,
default 180s) rather than the 30s budget used for calls where giving up early is
harmless. That budget axis is about *the cost of giving up*, not literally
reads vs. writes — see the comment on `max_retry_elapsed_ms/1` for the full
rationale. The advisory `invalidate_on_paths` lint deliberately stays on the
short budget: its reads (`get_repo_tree`, `get_pr_comments`) only gate a
cosmetic warning, so a failure just skips it.

### On a try — the same gate (fail-closed)

A delegation makes its holder a member of the pull request, and a member may
`bors try`. A try builds the head on the trying branch, so it meets the gate
that an approval meets: before a `bors try` from someone whose standing comes
only from a delegation (not a project member or reviewer), `verify_for_try/2`
runs the merge-time check against `patch.commit`, with the same revocation
and the same fail-closed refusal. The check reads the delegation's paths in
the `bors.toml` of the base the command saw. The attemptor then builds only
that commit, into that base: if the head has moved, or a person has changed
the base, by the time it takes the try, it does not start it, and says so.
A base that bors moved for the patch's bundle ends nothing. A try that waits
behind another keeps the head and the base it was asked for, and is built
from that head into that base when its turn comes; if the pull request has
another head by then, nothing is built, bors says so, and the next waiting
try starts.

### `bors retry`

`bors retry` needs only member standing, and repeats the last approval or try
in the name of whoever gave it. The log records the head each command was
given at, and an approval is replayed only at that head: after a push, a
retry cannot restore the approval the push cancelled, and the new head needs
a fresh `r+`, which goes through the gate. A replayed try is asked for by
whoever retries, and meets the gate a `bors try` from them would. A retry
that finds `bors r-`, `bors try-`, a close or a draft after the last approval
or try repeats nothing, and its reply says which, and who said `bors r-` or
`bors try-`.

The log records the base as well, and an approval is replayed only into the
base it was given for (see
[An approval is for a head and a base](#an-approval-is-for-a-head-and-a-base)).

At the same head, the approval is repeated only if whoever gave it could give
it now. A retry comes after the approval stopped standing (a failed build, a
timeout, a conflict), so it is a new approval in an old name, and not the
bookkeeping of one that stands. Its giver must pass the reviewer check on the
pull request when the retry is handled, and a giver who passes it by a
delegation meets the merge-time gate again (`verify_for_replay/2`), with its
revocation and its fail-closed refusal. So a retry does not queue the
approval of a delegate whose delegation was removed with `bors delegate-`
or has expired, nor that of a reviewer who has left the project: it says
who gave the approval and asks for a new `r+`. After a close that is not a
merge, or a draft, it finds nothing to repeat, whoever gave the approval:
they end it as `bors r-` does (see
[On close, convert-to-draft or a change of base](#on-close-convert-to-draft-or-a-change-of-base-full-wipe)).

### After approval — an approval needs its giver's standing to enter a batch

The merge-time gate runs when the `r+` is issued. The approval it lets
through goes into a batch at once, or waits to enter one: held on the patch
row for its bundle (`bundle_reviewer`, `Bundles.hold_approval/4`) until the
rest of the bundle is approved, which can take days, or waiting to be queued
(the batcher's prerun poll, while a PR status is pending or a read has
failed). The rule:

- **An approval in no batch needs its giver's standing to enter one.**
  Where a held or waiting approval enters a batch, its giver must pass the
  reviewer check on the pull request (`Permission.permission?(:reviewer, …)`,
  as `bors retry` checks it); if not, the approval is discarded, and bors
  says on the pull request who gave it and that a reviewer can approve with
  `bors r+`. `bors delegate-` (both forms) and the sweep that deletes an
  expired delegation act on a held approval up front: one that the
  delegation's holder gave is discarded if the holder may no longer approve
  the pull request, and the reply or the notice says so. One that waits to be
  queued cannot be told from the database, so they claim nothing about it:
  the wait ends it when the statuses come. The check where it enters a batch
  is the fallback for the time between an expiry and the sweep, for a
  reviewer who left the project, and for any path that ends a delegation
  with nothing said of the approval. `bors delegate-` and the sweep run
  outside the batcher, so they and the batcher take the patch row's lock
  (`Patch.for_update/1`): the batcher reads a bundle's members, checks them
  and links them to a batch in one transaction under their locks, and a
  held approval is discarded under the lock only while it is in no batch.
  The reply then says what the queue holds.
- **Once in a batch (waiting or running), it stands** until it merges, a
  push cancels it, or someone says `bors r-`. If the delegation that
  authorized it then expires or is removed with `bors delegate-`, it still
  counts: the batch stays queued, and nothing re-validates delegation state.

The giver is recorded with the approval: `Batcher.reviewed/7` carries the
user who gave it, as does the wait, and a held approval keeps it in
`bundle_approver_id`. It is not read from the name the approval is given
under, which `bors r=` sets to other names, so a delegate's `bors r=someone`
is the delegate's approval. A held approval from before bors recorded givers
is matched by that name as a login; one whose name is no user's login is not
checked.

While bors waits for the statuses, the approval in force is the last one
logged, and a wait that is not that approval's ends (`prerun_wait/4`). So a
second person's approval of the same head into the same base replaces the
first: the first's wait ends, saying nothing, and the second's goes on. If
that second person may no longer approve when the statuses come, nothing is
queued, bors says so, and the pull request needs a fresh `bors r+`. The log
records who said each command, who is the approval's giver: `bors r=` is
logged under the person who said it, and a retry repeats an approval in its
giver's name and is logged as a retry, which the wait passes over. A wait
with no giver, or an approval logged with no user, is not compared.

A `bors r-`, a close or a draft ends every wait whose approval was given
before it, whatever is logged after it. `Batcher.reviewed/7` carries where
the patch's log stood when the approval was given (`Logging.last_entry/1`),
the wait keeps it, and the wait's next poll ends it, saying nothing, if the
log has a withdrawal after the approval's own entry
(`Logging.withdrawn_since?/2`). So after `bors r-`, an approval given again
is queued, or waits, on its own, and the earlier wait ends at its next poll;
one that bors refuses, for a label, a failed status or anything else, leaves
nothing to queue. A `bors r-` on an earlier line of the comment that gives
the approval comes before it, and ends only the waits before that comment.
A retry's wait has the log as the retry found it, and the retry's entry
stands for the approval it repeats. A wait that nobody withdrew goes on,
also when a later `bors r+` of its giver is refused: that approval stands.

The head and the base are bound already (see
[An approval is for a head and a base](#an-approval-is-for-a-head-and-a-base)),
so the path gate does not run again where an approval enters a batch. What
is checked is the giver's standing: a delegation that still exists and has
not expired, or a reviewer's place on the project. A narrowing of the base's
`restrict_to_paths` after the approval therefore does not stop a held or
waiting approval, where a `bors retry`, which reruns the gate, is stopped.

Why the line is at the batch:

- The approval was verified fail-closed at the moment it was given. A batch
  is the queue: an approval in it has been acted on, and any reviewer can
  retract it with `bors r-`.
- An approval in no batch has not been acted on yet, and may wait for days.
  Queueing it is a decision made then, so it is made with its giver's
  standing as it is then, as a retry's is.
- The *security-motivated* invalidation path cannot race an approval in
  either place: path-based revocation only triggers on a push, and a push
  already cancels the in-flight batch (the `synchronize` handler), drops the
  held bundle approval (the batcher's cancel path), or ends the wait (the
  poll compares the head with the one the wait began at), so re-approval
  after the push goes back through the fail-closed gate. `bors retry` does
  not replay an approval at a head pushed since it was given (see above).
  The same holds for the base, which the pull request's author can change
  with no push (see
  [below](#an-approval-is-for-a-head-and-a-base)).

The user-facing messages say which case the delegate's approval is in. When
a delegation expires or is removed with `bors delegate-`, the expiry notice
or the acknowledgment says that an approval held for the bundle was
discarded and that a reviewer can approve with `bors r+`, or that one in a
batch still counts and how to retract it. An approval waiting to be queued
is ended at the wait's next poll, with a comment saying who gave it and that
they may not approve the pull request now. The pre-expiry warnings tell a
delegate whose approval is held for the bundle that it will be discarded at
expiry unless the bundle has entered the queue by then, and one whose
approval is in a batch that it is not affected (it can still be dropped by a
push, `bors r-`, or a failed build, after which re-approving requires a
fresh delegation: `bors retry` does not repeat the old one, see above). The
rule, in one line:
**an approval needs its giver's standing until it enters a batch; expiry or
revocation never voids one in a batch, and blocks future approvals.** The
checks backing these messages are
`BorsNG.Database.Context.Delegation.approval_after_undelegation/2` and
`standing_approval?/2`; the batcher's are `activate_given/5` and
`drop_held_without_standing/2`.

### On close, convert-to-draft or a change of base (full wipe)

Three lifecycle events drop a PR's delegations outright, independent of the
path-based checks above: **converting the PR to a draft**, **closing it
without merging**, and **changing its base branch**.

The first two signal the PR is no longer an active candidate to merge under
the granted trust, so bors wipes every delegation on the patch (and
reconciles the `delegated` label off). A PR that GitHub reports as merged is
left alone — its delegations simply expire and are swept normally. That is a
merge made on GitHub, and one by bors without `use_squash_merge`, which
pushes a merge of the head to the base. With `use_squash_merge`, bors pushes
a squash of the PR to the base and closes the PR itself, so GitHub reports a
close that is not a merge, and its delegations are wiped as for any such
close. These wipes live in the `do_webhook_pr` handler; see
`LIFECYCLE_LABELS.md` (the `delegated` reconcile-points table) for the full
lifecycle.

They end the PR's approval too, whoever gave it, as `bors r-` does: they
cancel its batch and drop an approval held for its bundle, and they log an
entry (`Logging.log_approval_ended/2`) that both readers of the log stop at.
So after a reopen, or "ready for review", at the same head and base,
`bors retry` finds nothing to repeat (not even a try, as after `bors r-`),
and a wait to queue the approval ends at its next poll. The approval needs a
new `bors r+`. A close that GitHub reports as a merge logs nothing. A squash
merge by bors (`use_squash_merge`) is reported as a close that is not a
merge, as above, and logs the end of the approval after the merge, as any
close does: a `bors retry` then finds nothing to repeat.

A change of base moves the pull request onto another branch's `[delegation]`
options (see [bors.toml provenance](#borstoml-provenance)). The wipe is in
`Syncer.sync_patch/2`, where every base that comes from GitHub is stored, and
in one transaction with the new base: a command that reads the new base finds
no delegation, and one that read the old base is checked against the old
base's lists. It therefore does not depend on the `edited` webhook arriving;
the webhook path (`tell_base_changed/3` in `webhook_controller.ex`) adds the
comment and reconciles the label. On a push, a close or a draft it does so
after the event has cast its cancels, which bors casts before it sends
anything to GitHub; on any other event, before the event's own handling. As
a revocation it voids no approval in a batch; what the change of base itself
does to an approval is the next section.

`bors d+` reads the base's `bors.toml` before it delegates, and a change of
base can land meanwhile. The sync takes the patch row's lock
(`Patch.for_update/1`) and reads the row again under it before it ends the
delegations, and `bors d+` writes its delegation under the same lock, only
while the row has the base whose `bors.toml` it read. A change that lands
first leaves `bors d+` nothing to write, and it says that the base changed;
one that lands after ends the new delegation with the others.

A base that bors changed itself is not a person's choice and ends nothing:
bors retargets the members of a bundle when it queues them, and records the
new base on the row before GitHub's `edited` event echoes it, so the sync sees
no difference. Two cases do end the delegations though no person chose the
base. If that echo outruns bors's own write, the sync takes the base for a
person's. And when a base branch is deleted after its pull request merged,
GitHub (or bors, with `update_base_for_deletes`) retargets the pull requests
that were based on it, and bors does not record that. Both cost a `bors d+`,
and a `bors r+` where an approval was held or waiting.

### An approval is for a head and a base

This is not about delegations alone: it holds for a reviewer's approval too,
and it is here because the two bindings were written together.

An approval is of what the pull request changes. That depends on its head,
and as much on its base: a pull request into `side` shows what it adds to
`side`, and merged into `master` it brings everything that `side` has and
`master` lacks, which no reviewer of it was shown. The author chooses both,
at any time. So bors takes an approval as given for the head and the base
the pull request had when the command was handled, and uses it for nothing
else:

| Where the approval is | A push | A change of base by a person |
|---|---|---|
| On its way to the batcher (`Batcher.reviewed/7` carries both) | Not queued | Not queued |
| Waiting to be queued (the prerun poll, `prerun_wait/4`) | Ends the wait | Ends the wait |
| Held for the rest of its bundle (`bundle_reviewer` on the row) | Dropped, by the push's cancel | Dropped, in the write that stores the new base (`Syncer.sync_patch/2`); not held if the base changed before it was written (`Bundles.hold_approval/4`, under the row's lock) |
| In a waiting or running batch | Cancelled | Stays: the batch merges into the branch it was made for, which is the approved one |
| In the log, for `bors retry` to repeat (`log.commit`, `log.into_branch`) | Not repeated | Not repeated |

"The base it had" allows for the one move that no person makes: when bors
queues a stacked bundle it moves each member's base to the bundle's target
and keeps the old one in `retargeted_from`, which a person's later change of
base forgets. An approval given for either counts (`Patch.base?/2`), so a
retry after a bundle's failed build still repeats its members' approvals,
and one that waits for its statuses is queued when they come. A base
changed and changed back is the approval's base again.

A pull request whose base changes while it is queued is merged into the old
base, and GitHub then shows it open against the new one. bors has always
done that; it is left alone because the merge is the approved one.

## GitHub API file ceilings

The two compares hit two different GitHub endpoints with two different,
silently-enforced ceilings. These were verified empirically against
`leanprover-community/mathlib4` (PR #31786 / its 7905-file commits).

### `compare(base...head)` — 300 files, first page only

- Returns **at most 300 changed files**, and only on the **first page**. There
  is no file pagination: page 2 returns zero files, and the page-1 `Link`
  header carries no `rel="next"` for files (it paginates *commits* only).
- **Truncation signal:** `length(files) == 300`. We cannot retrieve files
  301+, so hitting 300 means "there may be more we can't see."
- Docs: [Compare two commits](https://docs.github.com/en/rest/commits/commits#compare-two-commits)
  — *"The list of changed files is only shown on the first page of results, and
  it includes up to 300 changed files for the entire comparison."*

### `pulls/{n}/files` — 3000 files, via real pagination

- Returns up to a **3000-file** hard ceiling, paginated (default 30/page, max
  `per_page=100`). The cap is enforced **silently by returning empty `[]`
  pages** past 3000 — and the `Link` header *lies*: for PR #31786 it advertised
  `rel="last"` at the diff's true size (~7210 files) even though data stops at
  3000.
- **Pagination must stop on the first short/empty page** (`length < per_page`),
  *not* on the absence of `rel="next"` — otherwise a 7000-file PR triggers
  dozens of wasted requests fetching empty pages.
- **Truncation signal:** the PR object's `changed_files` field (from
  `GET /pulls/{n}`) exceeds what we retrieved, or we simply hit 3000.
- Docs: [List pull requests files](https://docs.github.com/en/rest/pulls/pulls#list-pull-requests-files)
  — *"Responses include a maximum of 3000 files."* (`per_page` "max 100" is the
  page size, not a page count.)

### Why `pr_diff` uses the PR-files endpoint

`compare(into_branch, head)` is, three-dot, identical to the PR's own file list
(`into_branch` is the PR base, `head` is `patch.commit`). Sourcing `pr_diff`
from `pulls/{n}/files` raises its ceiling from 300 to 3000 — a real correctness
win, since an incomplete filter causes under-revoke. `delta` has no PR-files
equivalent (it is an arbitrary commit range) and is stuck at 300.

## Truncation policy

The two truncation cases are **not** equally severe, and treating them the same
creates a bad failure mode (see "un-actionable delegations" below). They are
handled separately:

| Case | Meaning | Handling |
|------|---------|----------|
| **`delta` truncated** (>300 files changed *after* delegation) | The delta may be incomplete, but it is dominated by base-merge noise that the `pr_diff` filter removes; an unacceptable path can only be hidden if it is also **authored** | **Filter first, then conditionally fail safe** (see below). |
| **`pr_diff` truncated** (>3000 files in the whole PR) | Only the *noise filter* is incomplete; `delta` is still fully known | **Delta-only fallback.** Evaluate `delta` without the intersection. Can only over-revoke (a base-merge file may count as authored), never under-revoke. |
| **`delta` empty** (no changes since delegation) | Nothing to check | **Short-circuit.** Do not even fetch `pr_diff`; the delegation stands. |

### The truncated-`delta` rule, refined

A naive "any `delta` truncation → revoke" is wrong. The truncated overflow
is overwhelmingly base-merge files — exactly the noise `pr_diff` strips — so by
itself it proves nothing. `delta` truncation is only dangerous when it could
hide the *newness* of an **authored** unacceptable path. So the check is
filtered, not raw:

1. Intersect the (possibly truncated) `delta` with `pr_diff` and classify the
   result. Any unacceptable path here revokes with its **specific** reason
   (sensitive / out-of-scope), truncation or not.
2. If nothing visible is unacceptable **and** `delta` was truncated, fall back
   to `:too_large` **only if some authored path (`pr_diff`) is unacceptable at
   all** — i.e. the truncation could be masking whether that path is new. If
   every authored path is in scope, the hidden overflow is all base-merge noise
   and cannot hide an authored violation, so the delegation stands.

When `pr_diff` itself is truncated (`:no_filter`), we cannot bound the authored
set, so any `delta` truncation conservatively fails safe — the over-revoke
direction, consistent with the delta-only fallback above.

### Why the split, and "un-actionable delegations"

Failing closed on *any* truncation would make a large PR **un-actionable from
the moment it is delegated**: the delegate could never `bors r+`, even after
touching nothing, purely because the PR was big when they were handed the keys.

The split avoids this. The decisive test case:

| >3000-file PR, **no changes** after delegation | Split policy | Block-on-any-truncation |
|---|---|---|
| `bors r+` | empty `delta` → nothing to check → **approves** ✅ | `pr_diff` truncated → **denied** ❌ |

Under the split policy, a delegation becomes un-actionable only if the
delegate's own post-delegation changes exceed ~300 files **and** include an
authored path outside the configured scope (per the refined truncated-`delta`
rule above). Syncing the base branch — even a busy one that pushes the raw
`delta` well past 300 — is *not* enough on its own; it is all base-merge noise.
The remaining un-actionable case is within the delegate's control and arguably
*should* demand a fresh human review. A large but finished PR stays fully
delegatable.

## User-facing messages

The entire feature reduces, for users, to one rule stated without any API
detail:

> If a change is too big for bors to check the full list of changed files, it
> assumes a protected path *might* have been touched and plays it safe.

The recurring phrase **"too many files for bors to check the full list"** is
deliberately honest (it implies the remedy — a smaller change) and never leaks
that the real cause is an API ceiling. The three places it surfaces:

1. **Standing note at delegation** (always, when either list is set): states
   the delegated scope (`restrict_to_paths`, if set) and the always-sensitive
   paths (`invalidate_on_paths`), and adds that bors also revokes "if a later
   push changes too many files for it to check the full list — even if it stays
   within scope."

2. **Revoke comment on push** (the truncation branch): "the latest push changed
   too many files for bors to check against the paths listed in
   `[delegation] invalidate_on_paths`, so it was revoked as a precaution."

3. **Approval denied at `bors r+`** (the fail-closed gate): "this pull request
   changes too many files for bors to check against the paths listed in
   `[delegation] invalidate_on_paths`. A reviewer needs to approve directly, or
   re-delegate after the change is split up."

In the ordinary (non-truncation) case, the revoke comment names the offending
path and *why* it was unacceptable — either "touched `path`, which is outside
the paths this delegation covers" (allow-list) or "touched `path`, which is
listed in `[delegation] invalidate_on_paths`" (deny-list) — so the author knows
whether to narrow their change or seek a fresh review.

A *proactive* large-PR heads-up at delegation time was considered and dropped:
under the split policy a large PR alone is no longer noteworthy (only a large
*post-delegation* push is), and that cannot be predicted when the delegation is
issued.

## Known limitations

- **Missed-push window.** All checks compare against the stored `patch.commit`,
  which the `synchronize` handler updates *synchronously* before spawning the
  (fire-and-forget) push-path invalidator. Two distinct races sit behind this,
  with different backstops — and crucially, **neither lets unverified content
  merge; the residual cost is an availability stall, not an integrity bypass:**
  - *Webhook delivered, async revocation not yet landed.* `patch.commit` is
    already fresh, so the **synchronous merge-time gate** re-derives the verdict
    from it at `r+` time regardless of whether the background invalidator has
    finished. This is the race the gate exists to close.
  - *Webhook never processed (dropped, or bors was down).* `patch.commit` stays
    stale, so the gate — which trusts the stored commit and does not re-fetch —
    cannot see the new head. The **batcher's `:race` guard** is the backstop
    here: at staging it compares the *live* head against `patch.commit`
    (`batcher.ex`) and refuses to merge a head that has moved, so the unverified
    push is dropped rather than merged. A later push (or re-`r+`) then re-gates
    against the new head and self-heals. Every `pull_request` event, and a
    review, stores the head it carries, and the `:race` guard cannot tell a
    head stored that way from one that was checked, so the webhook handles a
    head that moved under any such event as a push (`sync_pr/3` in
    `webhook_controller.ex`): it cancels the patch's batch and try and runs
    the push-path invalidator.

  Because a merge requires the live head to equal the `patch.commit` the gate
  blessed — and a push also cancels any in-flight batch (`Batcher.cancel` in the
  `synchronize` handler) — there is no path that merges a head bors never
  verified. The integrity guarantee in the second case rests entirely on the
  batcher's live-head `:race` check; weakening or bypassing it would turn the
  gate's reliance on a possibly-stale `patch.commit` into a real bypass.
- **`pr_diff` delta-only fallback over-revokes.** For a >3000-file PR whose
  `delta` includes base-merge content, the missing noise filter may revoke a
  delegation that a complete filter would have spared. This is the accepted
  safe direction.
- **`delta` is hard-capped at 300 by GitHub** with no pagination escape. This
  no longer revokes on its own (the filter runs first), but a post-delegation
  push that both exceeds 300 changed files *and* touches an out-of-scope
  authored path is un-mergeable by a delegate by design: the truncation hides
  whether that path is new, so bors fails safe.
- **Per-branch config and retargeting.** `[delegation]` options are read from
  the PR's base branch, and retargeting a PR (GitHub's *edit base*) ends its
  delegations rather than moving them onto the new branch's rules; see
  [bors.toml provenance](#borstoml-provenance). A delegation given on a pull
  request whose base has no `[delegation]` table is still unrestricted, by
  that branch's choice: whoever delegates there delegates everything.

See also [bors-ng/rfcs](https://github.com/bors-ng/rfcs) for broader design
documentation.
