defmodule BorsNG.Database.Context.Delegation do
  @moduledoc """
  Lifecycle management for PR delegations (`UserPatchDelegation`).

  Two kinds of work live here:

    * `sweep/0` — the time-driven pass. It deletes delegations that have
      passed their `expires_at` (posting an "expired" notice), posts warnings
      as a delegation approaches expiry (a week out, then a day out), and
      backfills `default_expiry_sec` onto any lingering forever-delegations.
      There is no GitHub event for "a delegation just expired" or "expires
      soon", so this has to be polled; `BorsNG.Worker.DelegationTimer` runs it
      on an interval.

    * `reconcile_default_expiry/2` — the config-driven part. When bors reads a
      `bors.toml` that sets `default_expiry_sec`, any forever-delegations on
      that PR get retroactively stamped with the default. This is invoked
      eagerly at the point bors observes the `bors.toml` (a `bors delegate`
      command or a patch preflight), and is also called from the `sweep/0`
      backfill pass so it eventually catches PRs that aren't otherwise
      touched after the default is first configured.

  Note that expiry is *enforced* lazily in
  `BorsNG.Database.Context.Permission.patch_delegated_reviewer?/2`, which
  ignores delegations whose `expires_at` has passed. The deletes here are
  therefore housekeeping plus notification, not access control.

  An approval needs its giver's standing to enter a batch. Once in one
  (waiting or running), it stands until it merges, a push cancels it, or
  someone says `bors r-`: neither expiry nor `bors delegate-` withdraws it,
  and the warning and expired notices say so (`standing_approval?/2`). An
  approval that the expiring delegate gave and that is in no batch yet, held
  for the pull request's bundle, is discarded when the sweep deletes the
  delegation, and the expired notice says so; the warning before expiry says
  that it will be. Between the expiry and the sweep, the batcher discards it
  itself if the bundle queues, as it ends an approval that waits to be
  queued. See DELEGATION_INVALIDATION.md, "After approval".
  """

  use BorsNG.Database.Context

  alias BorsNG.Command
  alias BorsNG.Database.Context.Permission
  alias BorsNG.GitHub
  alias BorsNG.Worker.Batcher.Bundles
  alias BorsNG.Worker.Batcher.GetBorsToml
  alias BorsNG.Worker.Labeler

  require Logger

  # Warning tiers, ordered from earliest to latest. Each fires once when a
  # delegation enters its window, recording the time in its own column so it
  # isn't repeated. The windows are disjoint — each is bounded below by the
  # next tier's threshold — so a single sweep posts at most one warning per
  # delegation, while a long-lived delegation still gets each warning in turn
  # (a week out, then a day out).
  @day_sec 24 * 60 * 60
  @week_sec 7 * @day_sec
  @warning_tiers [
    {:week_warning_sent_at, @day_sec, @week_sec, "a week"},
    {:warning_sent_at, 0, @day_sec, "24 hours"}
  ]

  @doc """
  Run the time-driven delegation pass: expire past-due delegations, warn about
  delegations approaching expiry (a week out, then a day out), and backfill
  `default_expiry_sec` onto forever-delegations whose PR hasn't been touched
  since the default was set.

  Backfill runs last so that a short default doesn't produce both a backfill
  comment and an expiry warning in the same tick; the warning, if any, lands on
  the following sweep.
  """
  def sweep do
    expire_delegations()
    warn_delegations()
    backfill_default_expiry()
  end

  @doc """
  `reconcile_default_expiry/2` with the default of the patch's base branch,
  where a delegation's configuration comes from. Reads it only for a patch
  with a delegation that has no expiry.
  """
  def reconcile_default_expiry(%Patch{} = patch) do
    forever =
      from(d in UserPatchDelegation, where: d.patch_id == ^patch.id and is_nil(d.expires_at))

    if Repo.exists?(forever), do: backfill_patch(patch), else: []
  end

  @doc """
  Retroactively stamp `expires_at` on the forever-delegations of an open
  patch, using the `default_expiry_sec` observed in `bors.toml`.

  `default_expiry_sec` may be `nil` (no default configured), in which case
  this is a no-op. Returns the delegations that were stamped.
  """
  def reconcile_default_expiry(_patch, nil), do: []

  def reconcile_default_expiry(%Patch{open: false}, _duration), do: []

  def reconcile_default_expiry(%Patch{} = patch, duration) when is_integer(duration) do
    candidates =
      Repo.all(
        from(d in UserPatchDelegation,
          where: d.patch_id == ^patch.id and is_nil(d.expires_at),
          preload: [:user]
        )
      )

    case candidates do
      [] ->
        []

      delegations ->
        now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
        expires_at = NaiveDateTime.add(now, duration, :second)
        ids = Enum.map(delegations, & &1.id)

        Repo.update_all(
          from(d in UserPatchDelegation, where: d.id in ^ids),
          set: [expires_at: expires_at, updated_at: now]
        )

        post_backfill_comment(patch, delegations, expires_at, duration)
        delegations
    end
  end

  defp post_backfill_comment(patch, delegations, expires_at, duration) do
    project = Repo.get!(Project, patch.project_id)

    logins =
      delegations
      |> Enum.map(&"@#{&1.user.login}")
      |> Enum.uniq()
      |> Enum.join(", ")

    msg =
      ":hourglass: Existing delegations on this PR (#{logins}) will expire on " <>
        "#{Command.format_expires_at(expires_at)} " <>
        "(in #{Command.format_duration(duration)}) " <>
        "following a `default_expiry_sec` setting in `bors.toml`."

    safe_post_comment(project, patch.pr_xref, msg)
  end

  @doc """
  Whether `user`'s approval on this patch stands now: in a waiting or
  running batch (unbundled or bundled), or held for its bundle. Neither
  delegation expiry nor `bors delegate-` withdraws one in a batch: the
  merge-time delegation gate ran, fail-closed, when the `r+` was issued.
  One held for its bundle is in no batch yet, and needs its giver's standing
  to enter one: `approval_after_undelegation/2` discards it when its giver's
  delegation ends, so after that, one still held is one whose giver may
  still approve. Callers use this to acknowledge the standing approval in
  comments, not to alter it. See DELEGATION_INVALIDATION.md, "After
  approval".

  A batch records the name an approval was given under, which `bors r=`
  sets to other names; this matches it against `user`'s login.
  """
  def standing_approval?(patch_id, %User{id: id, login: login}) do
    Repo.exists?(
      from(p in Patch,
        where: p.id == ^patch_id and not is_nil(p.bundle_reviewer),
        where:
          p.bundle_approver_id == ^id or
            (is_nil(p.bundle_approver_id) and p.bundle_reviewer == ^login)
      )
    ) or
      Repo.exists?(
        from(l in LinkPatchBatch,
          join: b in Batch,
          on: l.batch_id == b.id,
          where: l.patch_id == ^patch_id and l.reviewer == ^login,
          where: b.state == ^:waiting or b.state == ^:running
        )
      )
  end

  @doc """
  The users the patch is delegated to. Read before deleting the
  delegations, for `approval_after_undelegation/2`.
  """
  def delegates(patch_id) do
    Repo.all(
      from(d in UserPatchDelegation,
        join: u in assoc(d, :user),
        where: d.patch_id == ^patch_id,
        select: u
      )
    )
  end

  @doc """
  What is left of an approval that one of `users` gave on the patch, once
  their delegations are deleted. Call it after the delete.

  An approval held for the patch's bundle and in no batch yet needs its
  giver's standing to enter one, so if one of `users` gave it and may no
  longer approve the pull request, it is discarded here: `{:discarded,
  login}`, with the giver's login. Otherwise `:stands` if one of `users` has
  an approval that stands (`standing_approval?/2`), or nil.

  An approval that bors waits to queue (the prerun poll) cannot be told
  from the database: the batcher checks its giver when the statuses come.

  The patch's row is read, and a held approval discarded, under the row's
  lock (`Patch.for_update/1`), which the batcher takes on every member as it
  links a bundle to a batch: the approval is discarded only if it is in no
  batch once the batcher has linked or let go of the bundle.
  """
  def approval_after_undelegation(%Patch{id: patch_id}, users) do
    {:ok, result} =
      Repo.transaction(fn ->
        patch = Repo.one!(Patch.for_update(patch_id))
        giver = Bundles.held_approver(patch)

        cond do
          giver != nil and Enum.any?(users, &(&1.id == giver.id)) and
            Bundles.held_outside_batch?(patch) and
              not Permission.permission?(:reviewer, giver, patch) ->
            Bundles.drop_held_approval(patch.id)
            {:discarded, giver.login}

          Enum.any?(users, &standing_approval?(patch.id, &1)) ->
            :stands

          true ->
            nil
        end
      end)

    result
  end

  # Whether the approval the patch holds for its bundle, in no batch yet, was
  # given by `user` under the delegation alone: the one its expiry discards.
  defp held_until_expiry?(patch, user) do
    giver = Bundles.held_approver(patch)

    giver != nil and giver.id == user.id and Bundles.held_outside_batch?(patch) and
      not Permission.permission?(:project_reviewer, user, patch)
  end

  defp expire_delegations do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    expired =
      Repo.all(
        from(d in UserPatchDelegation,
          where: not is_nil(d.expires_at) and d.expires_at <= ^now,
          preload: [:user, patch: :project]
        )
      )

    if expired != [] do
      ids = Enum.map(expired, & &1.id)

      Repo.delete_all(from(d in UserPatchDelegation, where: d.id in ^ids))

      expired_open = Enum.filter(expired, &(&1.patch && &1.patch.open && &1.patch.project))

      expired_open
      |> Enum.with_index()
      |> Enum.each(fn {d, idx} ->
        pace_comment(idx)
        post_expired_comment(d)
      end)

      # Reconcile the `delegated` label once per affected patch — a patch may
      # have had several delegations expire in the same tick. Done after the
      # deletes so the label reflects whether *any* delegation still stands;
      # this is the fix for the label being stranded when a delegation times
      # out (there's no GitHub event a workflow could react to).
      #
      # Paced with the lighter label throttle, not `pace_comment`: this loop
      # only writes labels (no comments), so the ~750ms content-creation budget
      # would just be dead sleep. `d.patch` carries its preloaded `:project`, so
      # `reconcile_delegated/1` reuses it rather than re-reading the project.
      expired_open
      |> Enum.uniq_by(& &1.patch_id)
      |> Enum.with_index()
      |> Enum.each(fn {d, idx} ->
        Labeler.pace_write(idx)
        Labeler.reconcile_delegated(d.patch)
      end)
    end
  end

  defp warn_delegations do
    Enum.each(@warning_tiers, &warn_tier/1)
  end

  defp warn_tier({column, lower_sec, upper_sec, label}) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    lower = NaiveDateTime.add(now, lower_sec, :second)
    upper = NaiveDateTime.add(now, upper_sec, :second)

    candidates =
      Repo.all(
        from(d in UserPatchDelegation,
          where: not is_nil(d.expires_at) and is_nil(field(d, ^column)),
          where: d.expires_at > ^lower and d.expires_at <= ^upper,
          preload: [:user, patch: :project]
        )
      )

    candidates
    |> Enum.filter(&(&1.patch && &1.patch.open && &1.patch.project))
    |> Enum.with_index()
    |> Enum.each(fn {d, idx} ->
      pace_comment(idx)

      if post_warning_comment(d, label) do
        d
        |> Ecto.Changeset.change(%{column => now})
        |> Repo.update!()
      end
    end)
  end

  # Find open patches that still carry forever-delegations and re-read each
  # one's `bors.toml`, so a `default_expiry_sec` configured after the fact gets
  # applied without waiting for the next command or batch on that PR. The
  # per-patch stamping and notification is handled by `reconcile_default_expiry/2`.
  defp backfill_default_expiry do
    patch_ids =
      Repo.all(
        from(d in UserPatchDelegation,
          where: is_nil(d.expires_at),
          distinct: true,
          select: d.patch_id
        )
      )

    patches = Repo.all(from(p in Patch, where: p.id in ^patch_ids and p.open == true))

    Enum.reduce(patches, 0, fn patch, posted ->
      pace_comment(posted)

      case backfill_patch(patch) do
        [] -> posted
        _ -> posted + 1
      end
    end)
  end

  defp backfill_patch(patch) do
    project = Repo.get!(Project, patch.project_id)
    conn = Project.installation_connection(project.repo_xref, Repo)

    # A read for the sweep and the batcher's preflight: a slightly stale
    # default-expiry config self-corrects on the next sweep, and `bors d+`
    # always reads fresh, so the cache is safe here and spares the sweep a
    # per-patch GitHub read.
    case GetBorsToml.get_cached(conn, patch.into_branch) do
      {:ok, toml} -> reconcile_default_expiry(patch, toml.delegation_default_expiry_sec)
      {:error, _} -> []
    end
  rescue
    e ->
      Logger.warning(
        "delegation: backfill failed for patch ##{patch.id}: #{Exception.message(e)}"
      )

      []
  end

  # Sleep ~750ms (+jitter) between comments so a busy tick doesn't trip
  # GitHub's secondary rate limit for content creation.
  defp pace_comment(0), do: :ok

  defp pace_comment(_idx) do
    unless Application.get_env(:bors, :is_test, false) do
      Process.sleep(750 + :rand.uniform(250))
    end
  end

  # The delegation is deleted: an approval its holder gave that is held for
  # the bundle, in no batch yet, goes with it.
  defp post_expired_comment(d) do
    note =
      case approval_after_undelegation(d.patch, [d.user]) do
        {:discarded, login} ->
          " I discarded the approval @#{login} gave, which this PR held for its bundle. " <>
            "A reviewer can approve it with `bors r+`."

        :stands ->
          " Note: the approval @#{d.user.login} already gave still counts — expiry does not " <>
            "withdraw a standing approval. A reviewer can retract it with `bors r-`."

        nil ->
          ""
      end

    msg =
      ":hourglass: Delegation for @#{d.user.login} on this PR has expired " <>
        "(at #{Command.format_expires_at(d.expires_at)}). " <>
        "Reply with `bors d+` or `bors d=#{d.user.login}` with a `for=` argument to re-delegate." <>
        note

    safe_post_comment(d.patch.project, d.patch.pr_xref, msg)
  end

  defp post_warning_comment(d, label) do
    now = NaiveDateTime.utc_now()
    secs_remaining = NaiveDateTime.diff(d.expires_at, now)
    duration_str = Command.format_duration(secs_remaining)

    # The delegate may have approved already. Expiry discards an approval
    # held for the bundle and in no batch yet, and leaves one in a batch: say
    # which situation they are in.
    note =
      cond do
        held_until_expiry?(d.patch, d.user) ->
          " The approval you gave, which this PR holds for its bundle, will be discarded " <>
            "when the delegation expires, unless the bundle has entered the queue by then."

        standing_approval?(d.patch_id, d.user) ->
          " Your existing approval is not affected — but if it is dropped (a new push, " <>
            "`bors r-`, or a failed build), approving again after the delegation expires " <>
            "will need a fresh delegation."

        true ->
          ""
      end

    msg =
      ":hourglass_flowing_sand: @#{d.user.login}, your delegation on this PR expires " <>
        "in less than #{label} " <>
        "(approximately #{duration_str}, at #{Command.format_expires_at(d.expires_at)})." <>
        note

    safe_post_comment(d.patch.project, d.patch.pr_xref, msg)
  end

  defp safe_post_comment(project, pr_xref, msg) do
    conn = Project.installation_connection(project.repo_xref, Repo)
    GitHub.post_comment!(conn, pr_xref, msg)
    true
  rescue
    e ->
      Logger.warning(
        "delegation: failed to post comment on PR ##{pr_xref}: #{Exception.message(e)}"
      )

      false
  end
end
