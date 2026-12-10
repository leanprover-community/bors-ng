require Logger

defmodule BorsNG.Worker.Batcher do
  @moduledoc """
  A "Batcher" manages the backlog of batches a project has.
  It implements this set of rules:

    * When a patch is reviewed ("r+'ed"),
      it gets added to the project's non-running batch.
      If no such batch exists, it creates it.
    * After a short delay, if there is no currently running batch,
      the project's non-running batch is started.
    * The project's CI is occasionally polled,
      if a batch is currently running.
      After polling, the completion logic is run.
    * If a notification related to the underlying CI is received,
      the completion logic is run.
    * When the completion logic is run, the batch is either
      bisected (if it failed and there are two or more patches in it),
      blocked (if it failed and there is only one patch in it),
      pushed to master (if it passed),
      or (if there are still CI jobs with no results) it is left alone.
  """

  use GenServer
  alias BorsNG.Database.Context.Delegation
  alias BorsNG.Database.Context.Logging
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Bundles
  alias BorsNG.Worker.Batcher.Dependencies
  alias BorsNG.Worker.Batcher.Divider
  alias BorsNG.Worker.Labeler
  alias BorsNG.Worker.Syncer
  alias BorsNG.Worker.Zulip
  alias BorsNG.Database.Repo
  alias BorsNG.Database.Batch
  alias BorsNG.Database.BatchState
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Status
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.GitHub
  alias BorsNG.Endpoint
  require BorsNG.Database.Patch
  import BorsNG.Router.Helpers
  import Ecto.Query

  @prerun_poll_period 1 * 60 * 1000

  @type batch_state :: :waiting | :running | :ok | :error | :conflict | :canceled

  # Public API

  def start_link(project_id) do
    GenServer.start_link(__MODULE__, project_id)
  end

  @doc """
  Queues the pull request under `reviewer`'s approval of `commit` into
  `base`: the head and the base branch that the pull request had when the
  approval was given (and, for a delegate, when it was checked against the
  delegation's paths). A push since then leaves it unqueued: the new commits
  were not approved, as a push cancels a patch already queued. So does a
  change of base by a person: what the pull request changes depends on its
  base, and nobody approved what it changes in another.

  `approver_id` is the user who gave the approval: `reviewer` is the name the
  batch records, which `bors r=` sets to other names. The approval enters a
  batch only if its giver may still approve the pull request when it does,
  whether that is at once, after a wait for the pull request's statuses, or
  when the rest of its bundle is approved.

  `mark` is where the patch's log stood when the approval was given
  (`Logging.last_entry/1`). If bors waits for the pull request's
  statuses to queue the approval, a `bors r-`, a close or a draft logged
  after the approval ends the wait (`Logging.withdrawn_since?/2`), whatever
  is logged after it.
  """
  def reviewed(pid, patch_id, reviewer, commit, base, approver_id, mark)
      when is_integer(patch_id) do
    GenServer.cast(pid, {:reviewed, patch_id, reviewer, commit, base, approver_id, mark})
  end

  # Casts, not calls: no caller uses a reply, and a call would block the
  # webhook process for as long as the batcher is busy — bundle activation
  # can hold it past the 5-second call timeout, crashing the caller.
  def set_is_single(pid, patch_id, is_single) when is_integer(patch_id) do
    GenServer.cast(pid, {:set_is_single, patch_id, is_single})
  end

  def set_priority(pid, patch_id, priority) when is_integer(patch_id) do
    GenServer.cast(pid, {:set_priority, patch_id, priority})
  end

  def status(pid, stat) do
    GenServer.cast(pid, {:status, stat})
  end

  def poll(pid) do
    send(pid, {:poll, :once})
  end

  def cancel(pid, patch_id, reason \\ :requested) when is_integer(patch_id) do
    GenServer.cast(pid, {:cancel, patch_id, reason})
  end

  def cancel_all(pid) do
    GenServer.cast(pid, {:cancel_all})
  end

  def link(pid, patch_id, pr_xrefs) when is_integer(patch_id) do
    GenServer.cast(pid, {:link, patch_id, pr_xrefs})
  end

  def stack(pid, patch_id, pr_xrefs) when is_integer(patch_id) do
    GenServer.cast(pid, {:stack, patch_id, pr_xrefs})
  end

  def unlink(pid, patch_id) when is_integer(patch_id) do
    GenServer.cast(pid, {:unlink, patch_id})
  end

  # Server callbacks

  def init(project_id) do
    # A cast: the registry is blocked starting this batcher. It has recorded
    # this batcher by the time the cast arrives, so this only registers a
    # batcher started some other way. See `Batcher.Registry.monitor/2`.
    BorsNG.Worker.Batcher.Registry.monitor(self(), project_id)

    Process.send_after(
      self(),
      {:poll, :repeat},
      trunc(Confex.fetch_env!(:bors, :poll_period) * :rand.uniform(2) * 0.5)
    )

    {:ok, project_id}
  end

  def handle_cast(args, project_id) do
    check_self(project_id)
    do_handle_cast(args, project_id)
    {:noreply, project_id}
  end

  # Deployed callers cast these; the handle_call clauses only serve calls
  # already in flight across a deploy.
  def handle_call({:set_is_single, _, _} = args, _from, project_id) do
    do_handle_cast(args, project_id)
    {:reply, :ok, project_id}
  end

  def handle_call({:set_priority, _, _} = args, _from, project_id) do
    do_handle_cast(args, project_id)
    {:reply, :ok, project_id}
  end

  def do_handle_cast({:set_is_single, patch_id, is_single}, _project_id) do
    case Repo.get(Patch, patch_id) do
      nil ->
        nil

      %{is_single: ^is_single} ->
        nil

      patch ->
        # Bundled patches queue as a unit, so the `single` setting applies
        # to all members, not just one.
        patch
        |> Bundles.members_or_self()
        |> Enum.each(fn p ->
          p
          |> Patch.changeset(%{is_single: is_single})
          |> Repo.update!()
        end)
    end
  end

  def do_handle_cast({:set_priority, patch_id, priority}, project_id) do
    case Repo.get(Patch, patch_id) do
      nil ->
        nil

      %{priority: ^priority} ->
        nil

      patch ->
        patch.id
        |> Batch.all_for_patch(:incomplete)
        |> Repo.one()
        |> raise_batch_priority(priority)

        # Bundled patches enter the queue at one priority level. A priority
        # change applies to all members.
        patch
        |> Bundles.members_or_self()
        |> Enum.each(fn p ->
          p
          |> Patch.changeset(%{priority: priority})
          |> Repo.update!()
        end)

        Project.ping!(project_id)
    end
  end

  def do_handle_cast(
        {:reviewed, patch_id, reviewer, commit, base, approver_id, mark},
        _project_id
      ) do
    case Repo.get(Patch.all(:awaiting_review), patch_id) do
      nil ->
        # Patch exists (otherwise, no ID), but is not awaiting review
        patch = Repo.get!(Patch, patch_id)
        project = Repo.get!(Project, patch.project_id)

        project
        |> get_repo_conn()
        |> send_message([patch], :already_running_review)

      # Pushed to since the approval: the push's own cancel found nothing to
      # cancel, since this cast had not arrived. The gate that a delegate's
      # approval met checked `commit`, not this head.
      %Patch{commit: head} = patch when head != commit ->
        Logger.info("Patch #{patch.id} moved from #{commit} to #{head} after its approval")

        Repo.get!(Project, patch.project_id)
        |> get_repo_conn()
        |> send_message([patch], :approval_head_moved)

      # Retargeted since the approval, by a person: the approval, and the
      # gate that a delegate's met, were of the pull request into `base`.
      %Patch{} = patch when is_binary(base) and not Patch.is_base(patch, base) ->
        Logger.info(
          "Patch #{patch.id} moved from base #{base} to #{patch.into_branch} after its approval"
        )

        Repo.get!(Project, patch.project_id)
        |> get_repo_conn()
        |> send_message([patch], {:approval_base_changed, base})

      patch ->
        # Patch exists and is awaiting review
        # This will cause the PR to run after the patch's scheduled delay
        # if all other conditions are met. It will poll if all conditions
        # except CI are met and those CI are :waiting.
        project = Repo.get!(Project, patch.project_id)
        repo_conn = get_repo_conn(project)

        approval = {reviewer, approver_id}

        case patch_preflight(repo_conn, patch) do
          {:ok, max_batch_size} ->
            activate_given(repo_conn, approval, patch, base, max_batch_size)

          {:waiting, toml} ->
            handle_waiting_preflight(repo_conn, approval, patch, 0, toml, mark)

          {:error, message} ->
            send_message(repo_conn, [patch], {:preflight, message})
        end
    end
  end

  def do_handle_cast({:status, {commit, identifier, state, url}}, project_id) do
    project_id
    |> Batch.get_assoc_by_commit(commit)
    |> Repo.all()
    |> case do
      [batch] ->
        batch.id
        |> Status.get_for_batch(identifier)
        |> Repo.update_all(set: [state: state, url: url, identifier: identifier])

        if batch.state == :running do
          maybe_complete_batch(batch)
        end

      [] ->
        :ok
    end
  end

  def do_handle_cast({:cancel, patch_id, reason}, _project_id) do
    # A bundled patch may hold an approval while its siblings await approval.
    # Canceling (r-, close, or new push) revokes it. Re-queueing the bundle
    # requires a fresh r+ on this member.
    Bundles.drop_held_approval(patch_id)

    patch_id
    |> Batch.all_for_patch(:incomplete)
    |> Repo.one()
    |> cancel_patch(patch_id, reason)
  end

  # Backwards compatibility for any in-flight 2-tuple casts (e.g. across a deploy).
  def do_handle_cast({:cancel, patch_id}, project_id) do
    do_handle_cast({:cancel, patch_id, :requested}, project_id)
  end

  def do_handle_cast({:cancel_all}, project_id) do
    waiting =
      project_id
      |> Batch.all_for_project(:waiting)
      |> Repo.all()

    running =
      project_id
      |> Batch.all_for_project(:running)
      |> Repo.all()

    # Capture each batch's patches (with its base branch) before mutating —
    # deleting a waiting batch removes its patch links — so the labels can be
    # reconciled off the queue at the end.
    affected =
      Enum.map(waiting ++ running, fn b ->
        {b.into_branch, b.id |> Patch.all_for_batch() |> Repo.all()}
      end)

    # An emptied queue needs fresh review everywhere. A solo patch's approval
    # dies with its batch links; a bundle member's held approval must die
    # with them too, or one member's later r+ would silently re-queue its
    # whole bundle.
    affected
    |> Enum.flat_map(fn {_branch, patches} -> patches end)
    |> Bundles.drop_held_approvals()

    Enum.each(waiting, &Repo.delete!/1)

    Enum.map(running, &Batch.changeset(&1, %{state: :canceled}))
    |> Enum.each(&Repo.update!/1)

    Enum.each(running, &send_zulip(&1, :canceled))

    repo_conn =
      Project
      |> Repo.get!(project_id)
      |> get_repo_conn()

    Enum.each(running, &send_status(repo_conn, &1, :canceled))
    Enum.each(waiting, &send_status(repo_conn, &1, :canceled))

    Enum.each(affected, fn {branch, patches} ->
      Labeler.reconcile_queue(repo_conn, branch, patches)
    end)
  end

  def do_handle_cast({:link, patch_id, pr_xrefs}, project_id) do
    patch = Repo.get!(Patch, patch_id)
    project = Repo.get!(Project, project_id)
    repo_conn = get_repo_conn(project)

    case Bundles.validate_link(patch, pr_xrefs, project_id) do
      {:error, reason} ->
        send_message(repo_conn, [patch], {:link_error, reason})

      {:ok, members} ->
        members = Bundles.form(members, project_id)
        xrefs = members |> Enum.map(& &1.pr_xref) |> Enum.sort()
        send_message(repo_conn, members, {:linked, xrefs})
    end
  end

  def do_handle_cast({:stack, patch_id, pr_xrefs}, project_id) do
    patch = Repo.get!(Patch, patch_id)
    project = Repo.get!(Project, project_id)
    repo_conn = get_repo_conn(project)

    target_xrefs =
      pr_xrefs
      |> Enum.uniq()
      |> Enum.reject(&(&1 == patch.pr_xref))

    case {pr_xrefs, target_xrefs} do
      {[], []} ->
        # Bare `bors stack`: infer the parent from the base branch chain.
        # A stacked PR's base branch is its parent's head branch.
        case Bundles.infer_stack_parent(patch, project_id) do
          {:ok, parent} ->
            do_stack(repo_conn, patch, parent.pr_xref, project)

          :error ->
            send_message(repo_conn, [patch], {:link_error, :cannot_infer})
        end

      {_, []} ->
        # Only this pull request's own number was given: refuse. This prevents
        # a typo from being read as the bare, inferring form.
        send_message(repo_conn, [patch], {:link_error, :self_stack})

      {_, [target_xref]} ->
        do_stack(repo_conn, patch, target_xref, project)

      _ ->
        send_message(repo_conn, [patch], {:link_error, :stack_usage})
    end
  end

  def do_handle_cast({:unlink, patch_id}, project_id) do
    patch = Repo.get!(Patch, patch_id)

    case patch.bundle_id do
      nil ->
        :ok

      bundle_id ->
        project = Repo.get!(Project, project_id)
        repo_conn = get_repo_conn(project)

        # Read the members before dissolving. Dissolve clears the
        # retargeted_from records that base restoration needs.
        members = Bundles.members(bundle_id)

        case Bundles.dissolve(bundle_id) do
          {:error, :in_batch} ->
            send_message(repo_conn, [patch], {:link_error, :in_batch})

          {:ok, _} ->
            # A member that held an approval for the bundle loses it during
            # dissolve. Unlike its siblings, it will not merge without a fresh r+.
            {held, rest} = Enum.split_with(members, &(&1.bundle_reviewer != nil))
            send_message(repo_conn, rest, :unlinked)
            send_message(repo_conn, held, {:unlinked, :fresh_approval_needed})
            restore_retargeted_bases(repo_conn, members)
        end
    end
  end

  def handle_info({:poll, repetition}, project_id) do
    check_self(project_id)

    if repetition != :once do
      Process.send_after(self(), {:poll, repetition}, Confex.fetch_env!(:bors, :poll_period))
    end

    case poll_(project_id) do
      :stop ->
        {:stop, :normal, project_id}

      :again ->
        {:noreply, project_id}
    end
  end

  def handle_info({:prerun_poll, try_num, args}, proj_id) do
    check_self(proj_id)
    {approval, patch, mark} = args

    Logger.info("Continue Poll Patch #{patch.id} prerun")

    project = Repo.get(Project, patch.project_id)
    repo_conn = get_repo_conn(project)

    case Repo.get(Patch.all(:awaiting_review), patch.id) do
      nil ->
        send_message(repo_conn, [patch], {:preflight, :duplicate})
        Logger.info("Patch #{patch.id} already left prerun, exiting prerun poll loop")

      # The captured patch struct is stale: it may have been bundled, or
      # retargeted by bors for its bundle, since the poll was scheduled.
      # Activate using the current row, not the snapshot. Its head and its
      # base as a person chose it are the exceptions: the wait is for an
      # approval of the head it began at, into the base it had then
      # (`prerun_wait/4`), and the next poll carries the snapshot on.
      current ->
        case prerun_wait(approval, mark, patch, current) do
          :go_on ->
            continue_prerun(repo_conn, approval, mark, patch, current, try_num)

          {:ended, :pushed} ->
            Logger.info("Patch #{patch.id} was pushed to during its prerun wait")
            send_message(repo_conn, [current], :approval_head_moved)

          {:ended, :retargeted} ->
            Logger.info("Patch #{patch.id} was retargeted during its prerun wait")
            send_message(repo_conn, [current], {:approval_base_changed, patch.into_branch})

          {:ended, reason} ->
            Logger.info("Patch #{patch.id} prerun wait ended: #{reason}")
        end
    end

    {:noreply, proj_id}
  end

  # Private implementation details

  defp poll_(project_id) do
    project = Repo.get(Project, project_id)

    incomplete =
      project_id
      |> Batch.all_for_project(:incomplete)
      |> Repo.all()

    incomplete
    |> Enum.map(fn %Batch{} = batch -> %{batch | project: project} end)
    |> sort_batches()
    |> poll_batches()

    if Enum.empty?(incomplete) do
      :stop
    else
      :again
    end
  end

  defp run(reviewer, patch, max_batch_size) do
    project = Repo.get!(Project, patch.project_id)
    repo_conn = get_repo_conn(project)

    {batch, is_new_batch} =
      get_new_batch(
        max_batch_size,
        patch.project_id,
        patch.into_branch,
        patch.priority,
        patch.is_single
      )

    %LinkPatchBatch{}
    |> LinkPatchBatch.changeset(%{
      batch_id: batch.id,
      patch_id: patch.id,
      reviewer: reviewer
    })
    |> Repo.insert!()

    # The patch is now on the queue (a :waiting batch); reflect that in the
    # labels. This also clears any lingering `awaiting-requeue` from a previous
    # failed build, since the PR has been put back on the queue.
    Labeler.reconcile_queue(repo_conn, patch.into_branch, [patch])

    Project.ping!(project.id)

    if is_new_batch do
      put_incomplete_on_hold(repo_conn, batch)
    end

    poll_after_delay(project)
    # Maybe not needed because bors adds a commit referencing this.
    # send_message(repo_conn, [patch], {:preflight, :ok})
    send_status(repo_conn, batch.id, [patch], :waiting)
  end

  # An approval on its way to a batch is `{reviewer, approver_id}`: the name
  # the batch records, and the id of the user who gave it, nil if bors was
  # not told (`approval_giver/1`). A wait for the statuses of a bundled
  # patch's member carries `:held_approval` instead, and reads the approval
  # from the member's row when it fires.
  #
  # An approval in no batch needs its giver's standing to enter one: given
  # now, after a wait (whose giver may have lost it since), or held for its
  # bundle (`drop_held_without_standing/2`). Once in a batch, it stands until
  # it merges, a push cancels it, or someone says `bors r-`.
  defp activate_given(repo_conn, approval, patch, base, max_batch_size) do
    {reviewer, giver} = approval_giver(approval)

    if may_approve?(giver, patch) do
      activate(reviewer, giver && giver.id, patch, base, max_batch_size)
    else
      Logger.info("Patch #{patch.id}: #{giver.login} may no longer approve it; not queued")
      send_message(repo_conn, [patch], {:approval_giver_gone, giver.login})
    end
  end

  # The name an approval is queued under, and the user who gave it: the one
  # bors was told, or for an approval that names none, the user whose login
  # is the name. Nil if there is none (a name given with `bors r=`).
  defp approval_giver({reviewer, approver_id}) when is_integer(approver_id) do
    case Repo.get(BorsNG.Database.User, approver_id) do
      nil -> approval_giver({reviewer, nil})
      giver -> {reviewer, giver}
    end
  end

  defp approval_giver({reviewer, nil}),
    do: {reviewer, Repo.get_by(BorsNG.Database.User, login: reviewer)}

  # Whether `giver` may approve the pull request now. An approval whose
  # giver bors cannot tell is not checked.
  defp may_approve?(nil, _patch), do: true

  defp may_approve?(giver, patch),
    do: BorsNG.Database.Context.Permission.permission?(:reviewer, giver, patch)

  # A reviewed patch that passed its own preflight enters the queue here. An
  # unbundled patch is queued directly (run/3, the upstream path); a bundled
  # one holds its approval on the patch row until every member of the bundle
  # is approved, then all members enter the same batch together (run_bundle/4).
  #
  # `base` is the base the approval was given for. The preflight has called
  # GitHub since the row was read, and a person may have changed the base
  # meanwhile: the approval is held only while the row still has it
  # (`Bundles.hold_approval/4`). An unbundled patch is queued into a batch for
  # the branch it was read with, which is the approved one.
  defp activate(reviewer, approver_id, patch, base, max_batch_size) do
    case patch.bundle_id do
      nil ->
        run(reviewer, patch, max_batch_size)

      bundle_id ->
        case Bundles.hold_approval(patch, reviewer, approver_id, base) do
          :base_changed ->
            Logger.info("Patch #{patch.id} moved from base #{base} before its approval was held")

            Repo.get!(Project, patch.project_id)
            |> get_repo_conn()
            |> send_message([patch], {:approval_base_changed, base})

          patch ->
            activate_bundle(patch, bundle_id, max_batch_size)
        end
    end
  end

  # A held approval is in no batch yet, so it enters the bundle's batch only
  # if its giver may still approve the pull request. One whose giver may not
  # (a delegation that expired before the sweep, or that ended with nothing
  # said of the approval, or a reviewer who left the project) is discarded,
  # and bors says so on its pull request. Returns the members as they are
  # after.
  defp drop_held_without_standing(members, repo_conn) do
    {members, dropped} = discard_held_without_standing(members)
    announce_dropped(repo_conn, dropped)
    members
  end

  # The database half of `drop_held_without_standing/2`: discards, and
  # returns the members as they are after, with each discarded member and
  # its giver's login, for `announce_dropped/2` to tell.
  defp discard_held_without_standing(members) do
    Enum.map_reduce(members, [], fn member, dropped ->
      giver = Bundles.held_approver(member)

      if is_nil(member.bundle_reviewer) or may_approve?(giver, member) do
        {member, dropped}
      else
        Logger.info(
          "Patch #{member.id}: #{giver.login} may no longer approve it; held approval dropped"
        )

        Bundles.drop_held_approval(member.id)

        {%{member | bundle_reviewer: nil, bundle_approver_id: nil},
         dropped ++ [{member, giver.login}]}
      end
    end)
  end

  defp announce_dropped(repo_conn, dropped) do
    Enum.each(dropped, fn {member, login} ->
      send_message(repo_conn, [member], {:held_approval_dropped, login})
    end)
  end

  # Bundle activation makes O(members) GitHub calls inside the batcher
  # process — a staleness compare per stack edge, a get/update per retargeted
  # member, and a full preflight per member, each with retry backoff — so a
  # large bundle blocks this project's batcher for the duration. Accepted for
  # now: realistic bundles are small, and the messages that arrive meanwhile
  # are casts that queue up. If it ever hurts, move the read-only checks
  # (stale_stack_pair, bundle_preflight) into a supervised task, and when it
  # reports clear, re-validate membership/approvals against the current rows
  # here before retargeting and queueing — the GitHub writes must stay
  # serialized in this process so an unlink cannot interleave with them.
  defp activate_bundle(patch, bundle_id, max_batch_size) do
    project = Repo.get!(Project, patch.project_id)
    repo_conn = get_repo_conn(project)

    members =
      bundle_id
      |> Bundles.members()
      |> drop_held_without_standing(repo_conn)

    pending = Bundles.unapproved(members)

    cond do
      pending != [] ->
        announce_bundle_waiting(repo_conn, patch, pending)

      (stale = Bundles.stale_stack_pair(repo_conn, members)) != nil ->
        # A stacked branch has become stale: the parent was amended after
        # stacking, or a webhook was missed. Hold the bundle instead of
        # merging stale content. Held approvals survive. A rebase clears
        # approval via the push webhook; a fresh r+ re-runs this check.
        {child, parent} = stale
        send_message(repo_conn, members, {:stack_stale, child.pr_xref, parent.pr_xref})

      true ->
        # Everything is approved and fresh. Normalize stacked members' bases
        # onto the final branch, then run bundle preflight. The current patch
        # already passed its own preflight.
        case normalize_bundle_bases(repo_conn, members) do
          {:error, :branch_mismatch} ->
            send_message(repo_conn, members, {:link_error, :branch_mismatch})

          {:error, xref} when is_integer(xref) ->
            send_message(repo_conn, members, {:stack_retarget_failed, xref})

          {:ok, members} ->
            activate_bundle_preflight(repo_conn, project, patch, members, max_batch_size)
        end
    end
  end

  # Tell the approver what the bundle awaits. When exactly one member remains,
  # tell that member it alone holds the bundle and what to do about it.
  defp announce_bundle_waiting(repo_conn, patch, pending) do
    others = Enum.reject(pending, &(&1.id == patch.id))

    if others != [] do
      send_message(repo_conn, [patch], {:bundle_waiting, Enum.map(others, & &1.pr_xref)})
    end

    case pending do
      [last] ->
        send_message(repo_conn, [last], {:bundle_last_unapproved, approval_blocker(last)})

      _ ->
        :ok
    end
  end

  defp approval_blocker(%Patch{open: false}), do: :closed
  defp approval_blocker(%Patch{is_draft: true}), do: :draft
  defp approval_blocker(_), do: :awaiting_review

  defp activate_bundle_preflight(repo_conn, project, patch, members, max_batch_size) do
    others = Enum.reject(members, &(&1.id == patch.id))

    case bundle_preflight(repo_conn, others) do
      :ok ->
        run_bundle(project, patch, members, max_batch_size)

      {:waiting, failed, toml} ->
        # That member's statuses are still pending. Its prerun poll re-enters
        # activate/3 once they settle. Held approvals make this check
        # idempotent. The poll carries a marker, not the reviewer name, so it
        # reads the approval as it stands when the poll fires.
        handle_waiting_preflight(repo_conn, :held_approval, failed, 0, toml, nil)

        repo_conn
        |> send_message(
          Enum.reject(members, &(&1.id == failed.id)),
          {:bundle_held, failed.pr_xref}
        )

      {:error, message, failed} ->
        send_message(repo_conn, [failed], {:preflight, message})

        repo_conn
        |> send_message(
          Enum.reject(members, &(&1.id == failed.id)),
          {:bundle_held, failed.pr_xref}
        )
    end
  end

  # Move every member's base branch to the bundle's final target before
  # queueing. Members based on their parent's branch are retargeted via
  # GitHub API. Fails closed: any API failure holds the bundle. The move is
  # not undone while the bundle exists. Stack edges continue to order any
  # future merge. The original base is recorded so dissolving can restore it.
  defp normalize_bundle_bases(repo_conn, members) do
    case Bundles.final_target(members) do
      {:ok, final} ->
        members
        |> Enum.reduce_while({:ok, []}, fn p, {:ok, acc} ->
          case retarget_patch(repo_conn, p, final) do
            {:ok, p} -> {:cont, {:ok, [p | acc]}}
            :error -> {:halt, {:error, p.pr_xref}}
          end
        end)
        |> case do
          {:ok, acc} -> {:ok, Enum.reverse(acc)}
          error -> error
        end

      {:error, :branch_mismatch} = error ->
        error
    end
  end

  defp retarget_patch(_repo_conn, %Patch{into_branch: final} = patch, final), do: {:ok, patch}

  defp retarget_patch(repo_conn, patch, final) do
    with {:ok, pr} <- GitHub.get_pr(repo_conn, patch.pr_xref),
         {:ok, _} <- GitHub.update_pr_base(repo_conn, %{pr | base_ref: final}) do
      # The "edited" webhook echoes this update. Writing it now keeps
      # activation working with the normalized base. The old base is kept so
      # dissolve can restore it. If the echo outruns this write, the syncer
      # treats it as a base bors did not record and clears bookkeeping. The
      # retarget stands. A later unlink leaves the base as is.
      patch =
        patch
        |> Patch.changeset(%{into_branch: final, retargeted_from: patch.into_branch})
        |> Repo.update!()

      send_message(repo_conn, [patch], {:retargeted, final})
      {:ok, patch}
    else
      _ -> :error
    end
  end

  # Undo queue-time retargeting when a bundle dissolves without merging. A
  # member whose base bors moved—and which still points where bors left it—
  # is retargeted back. This prevents an unlinked child from showing (and
  # squash-merging) its parent's changes. Bases a human has moved since, or
  # bases of closed pull requests, are left alone.
  defp restore_retargeted_bases(repo_conn, members) do
    Enum.each(members, fn patch ->
      cond do
        is_nil(patch.retargeted_from) or patch.retargeted_from == patch.into_branch ->
          :ok

        patch.open ->
          restore_base(repo_conn, patch)

        true ->
          # A closed pull request's base cannot be edited. If it is reopened,
          # its base is still where the bundle left it. Warn about this.
          send_message(repo_conn, [patch], {:base_restore_failed, patch.retargeted_from})
      end
    end)
  end

  defp restore_base(repo_conn, patch) do
    with {:ok, pr} <- GitHub.get_pr(repo_conn, patch.pr_xref),
         %{base_ref: current} when current == patch.into_branch <- pr,
         {:ok, _} <- GitHub.update_pr_base(repo_conn, %{pr | base_ref: patch.retargeted_from}) do
      patch
      |> Patch.changeset(%{into_branch: patch.retargeted_from})
      |> Repo.update!()

      send_message(repo_conn, [patch], {:base_restored, patch.retargeted_from})
    else
      %GitHub.Pr{} ->
        # The base was moved by hand after bors retargeted it. Respect that.
        :ok

      _ ->
        send_message(repo_conn, [patch], {:base_restore_failed, patch.retargeted_from})
    end
  end

  defp bundle_preflight(_repo_conn, []), do: :ok

  defp bundle_preflight(repo_conn, [patch | rest]) do
    case patch_preflight(repo_conn, patch) do
      {:ok, _} -> bundle_preflight(repo_conn, rest)
      {:waiting, toml} -> {:waiting, patch, toml}
      {:error, message} -> {:error, message, patch}
    end
  end

  # Queues the bundle, once its members are read again. Activation has
  # called GitHub since it read them, and `bors delegate-` or the expiry
  # sweep may have discarded an approval meanwhile, outside this process,
  # saying so. It does not enter the batch, and the bundle waits for it, as
  # activation would have.
  #
  # The members are read under their rows' locks (`Patch.for_update/1`),
  # checked, and linked to a batch in one transaction. `bors delegate-`
  # discards a held approval under the same lock, and only while it is in
  # no batch (`Delegation.approval_after_undelegation/2`): either it does
  # first and the bundle waits, or the links do and its reply says that the
  # approval counts.
  defp run_bundle(project, patch, members, max_batch_size) do
    repo_conn = get_repo_conn(project)

    {:ok, {outcome, dropped}} =
      Repo.transaction(fn ->
        locked =
          members
          |> Enum.map(& &1.id)
          |> Enum.sort()
          |> Map.new(&{&1, Repo.one!(Patch.for_update(&1))})

        {members, dropped} =
          members
          |> Enum.map(&Map.fetch!(locked, &1.id))
          |> discard_held_without_standing()

        case Bundles.unapproved(members) do
          [] -> {{:queued, link_bundle(project, members, max_batch_size)}, dropped}
          pending -> {{:pending, pending}, dropped}
        end
      end)

    announce_dropped(repo_conn, dropped)

    case outcome do
      {:queued, queued} -> queue_bundle(project, repo_conn, queued)
      {:pending, pending} -> announce_bundle_waiting(repo_conn, patch, pending)
    end
  end

  # Links the members to a batch for their branch, all or none, and returns
  # what `queue_bundle/3` needs. Run in `run_bundle/4`'s transaction.
  defp link_bundle(project, members, max_batch_size) do
    members = Bundles.stack_order(members)
    into_branch = hd(members).into_branch

    priority = members |> Enum.map(& &1.priority) |> Enum.max()
    is_single = Enum.any?(members, & &1.is_single)

    {batch, is_new_batch} =
      get_new_batch(
        max_batch_size,
        project.id,
        into_branch,
        priority,
        is_single,
        Enum.count(members)
      )

    # All members join the batch or none do. A crash after a partial insert
    # would leave a batch that merges only part of the bundle.
    Enum.each(members, fn p ->
      %LinkPatchBatch{}
      |> LinkPatchBatch.changeset(%{
        batch_id: batch.id,
        patch_id: p.id,
        reviewer: p.bundle_reviewer
      })
      |> Repo.insert!()
    end)

    {members, into_branch, batch, is_new_batch}
  end

  # Bundle equivalent of run/3: the same queueing sequence, N patches at once.
  # Each member's reviewer comes from its held approval. Kept separate so the
  # single-patch path stays untouched. Changes to the sequence in either
  # function must be mirrored in the other (`link_bundle/3` and this).
  defp queue_bundle(project, repo_conn, {members, into_branch, batch, is_new_batch}) do
    Labeler.reconcile_queue(repo_conn, into_branch, members)

    Project.ping!(project.id)

    if is_new_batch do
      put_incomplete_on_hold(repo_conn, batch)
    end

    poll_after_delay(project)
    send_status(repo_conn, batch.id, members, :waiting)
  end

  defp do_stack(repo_conn, patch, target_xref, project) do
    case Bundles.validate_link(patch, [target_xref], project.id, :stack) do
      {:error, reason} ->
        send_message(repo_conn, [patch], {:link_error, reason})

      {:ok, members} ->
        target = Enum.find(members, &(&1.pr_xref == target_xref))

        # The shape once this edge is recorded: `patch` stops being a root and
        # hangs under `target`. Check target-branch agreement against that
        # shape, so an inconsistent forest is refused here instead of wedging
        # at activation (`final_target`).
        staged =
          Enum.map(members, fn m ->
            if m.id == patch.id, do: %{m | stacked_on_id: target.id}, else: m
          end)

        cond do
          Bundles.creates_stack_cycle?(target, patch) ->
            send_message(repo_conn, [patch], {:link_error, :cycle})

          not Bundles.contains_head?(repo_conn, target, patch) ->
            # If the target contains this patch's head instead, the user most
            # likely commented on the parent. Name the fix.
            message =
              if Bundles.contains_head?(repo_conn, patch, target) do
                {:link_error, {:stack_reversed, target_xref, patch.pr_xref}}
              else
                {:link_error, {:not_rebased, target_xref}}
              end

            send_message(repo_conn, [patch], message)

          match?({:error, _}, Bundles.final_target(staged)) ->
            send_message(repo_conn, [patch], {:link_error, :branch_mismatch})

          true ->
            members = Bundles.form_stacked(members, patch, target, project.id)
            url = patch_url(Endpoint, :own_changes, patch.id)
            send_message(repo_conn, members, {:stacked, patch.pr_xref, target_xref, url})
        end
    end
  end

  def sort_batches(batches) do
    sorted_batches =
      Enum.sort_by(
        batches,
        &{
          -BatchState.numberize(&1.state),
          -&1.priority,
          &1.last_polled
        }
      )

    new_batches = Enum.dedup_by(sorted_batches, & &1.id)

    state =
      if new_batches != [] and hd(new_batches).state == :running do
        :running
      else
        Enum.each(new_batches, fn batch -> :waiting = batch.state end)
        :waiting
      end

    {state, new_batches}
  end

  defp poll_batches({:waiting, batches}) do
    case Enum.filter(batches, &Batch.next_poll_is_past/1) do
      [] -> :ok
      [batch | _] -> start_waiting_batch(batch)
    end
  end

  defp poll_batches({:running, batches}) do
    batch = hd(batches)

    cond do
      Batch.timeout_is_past(batch) ->
        timeout_batch(batch)

      Batch.next_poll_is_past(batch) ->
        poll_running_batch(batch)

      true ->
        :ok
    end
  end

  defp start_waiting_batch(batch) do
    project = batch.project
    repo_conn = get_repo_conn(project)

    {closed_links, links} =
      Repo.all(LinkPatchBatch.from_batch(batch.id))
      |> Enum.sort_by(& &1.patch.pr_xref)
      |> Enum.split_with(&(&1.patch.open == false))

    # The cheap half of the draft guard. `Command.run/1` refuses `r+` on a
    # draft and converting to draft cancels the batch, but both hang on a
    # webhook bors may never receive. `Syncer.sync_patch/2` writes `is_draft`
    # on every `pull_request` event, so the column costs nothing to read and
    # is fresher than the approval that queued this patch.
    #
    # This does not replace `draft_at_merge?/2`, and neither replaces this
    # one. A PR already drafted when the batch starts is caught here, before
    # it burns a CI run; a PR drafted *during* the build never passes through
    # here again, which is why the merge-time check reads live from GitHub.
    {draft_links, links} = Enum.split_with(links, & &1.patch.is_draft)

    # An ejected patch takes its whole bundle with it. Linked patches merge
    # together or not at all.
    {pulled_by_closed, links} = Bundles.split_pulled_by(closed_links, links)
    {pulled_by_draft, patch_links} = Bundles.split_pulled_by(draft_links, links)

    ejected_links = closed_links ++ draft_links ++ pulled_by_closed ++ pulled_by_draft
    Enum.each(ejected_links, &Repo.delete!/1)

    closed_patches = Enum.map(closed_links, & &1.patch)
    drafted_patches = Enum.map(draft_links, & &1.patch)

    send_bundle_pulled(repo_conn, Enum.map(pulled_by_closed, & &1.patch), closed_patches, :closed)
    send_bundle_pulled(repo_conn, Enum.map(pulled_by_draft, & &1.patch), drafted_patches, :draft)

    # A closed PR was already told when it closed. A draft has been told
    # nothing, so say why it is not building.
    send_message(repo_conn, drafted_patches, :draft_dropped_before_batch)

    # Approved, off the queue, and needing a human: the same standing as a
    # draft ejected at merge time, so drop what it held and flag it. A draft
    # cannot hold a bundle approval either (`Bundles.hold_approval/4`).
    dropped_by_draft = drafted_patches ++ Enum.map(pulled_by_draft, & &1.patch)
    Bundles.drop_held_approvals(dropped_by_draft)
    Labeler.mark_awaiting_requeue(repo_conn, batch.into_branch, dropped_by_draft)

    # A PR closed or drafted while queued has just left the queue; reconcile
    # its labels off. The links are gone now and these patches are dropped
    # from the reconcile below, so they wouldn't be touched otherwise.
    Labeler.reconcile_queue(
      repo_conn,
      batch.into_branch,
      Enum.map(ejected_links, & &1.patch)
    )

    # Stacked patches merge after the patch they stack on. Bundles merge as
    # contiguous units.
    patch_links = Bundles.sort_links_for_merge(patch_links)

    # If all patches were closed and removed, cancel the batch early
    if Enum.empty?(patch_links) do
      now = DateTime.to_unix(DateTime.utc_now(), :second)
      send_status(repo_conn, batch, :canceled)

      batch
      |> Batch.changeset(%{state: :canceled, commit: nil, last_polled: now})
      |> Repo.update!()

      send_zulip(batch, :canceled)
      Project.ping!(project.id)
      :canceled
    else
      stmp = "#{project.staging_branch}.tmp"

      base = get_base(repo_conn, batch.into_branch)

      tbase = %{
        tree: base.tree,
        commit:
          GitHub.synthesize_commit!(
            repo_conn,
            %{
              branch: stmp,
              tree: base.tree,
              parents: [base.commit],
              commit_message: "[ci skip][skip ci][skip netlify]",
              committer: nil
            }
          )
      }

      do_merge_patch = fn %{patch: patch}, branch ->
        pr = GitHub.get_pr!(repo_conn, patch.pr_xref)

        case branch do
          :conflict ->
            :conflict

          :canceled ->
            :canceled

          :race ->
            :race

          # Integrity invariant: never merge a head that differs from the
          # patch.commit everything upstream was authorized against. This live
          # head-vs-stored check is also the backstop the delegation merge-time
          # gate relies on: that gate verifies the *stored* patch.commit and
          # does not re-fetch, so if a `synchronize` was never processed it can
          # bless a stale-but-safe commit while the real head has moved on. This
          # comparison is what refuses that head. Weakening it (e.g. merging
          # without this live get_pr! check) would turn the gate's reliance on a
          # possibly-stale patch.commit into a real bypass. See
          # DELEGATION_INVALIDATION.md, "Known limitations — Missed-push window".
          _ when pr.head_sha != patch.commit ->
            :race

          _ ->
            GitHub.merge_branch!(
              repo_conn,
              %{
                from: patch.commit,
                to: stmp,
                commit_message:
                  "[ci skip][skip ci][skip netlify] -bors-staging-tmp-#{patch.pr_xref}"
              }
            )
        end
      end

      merge = Enum.reduce(patch_links, tbase, do_merge_patch)

      {status, commit} =
        start_waiting_merged_batch(
          batch,
          patch_links,
          base,
          merge
        )

      now = DateTime.to_unix(DateTime.utc_now(), :second)

      GitHub.delete_branch!(repo_conn, stmp)
      send_status(repo_conn, batch, status)

      case status do
        :running ->
          # when a batch starts set priority to 100
          # so that we can move patches to the "front of the line" without interrupting running batches
          raise_batch_priority(batch, 100)

        _ ->
          :ok
      end

      batch
      |> Batch.changeset(%{state: status, commit: commit, last_polled: now})
      |> Repo.update!()

      send_zulip(batch, status)

      # Now that the batch state is committed, reflect it in the queue labels:
      # a `:running` batch is "building", while a failed merge (:conflict /
      # :error) takes its patches off the queue.
      Labeler.reconcile_queue(repo_conn, batch.into_branch, Enum.map(patch_links, & &1.patch))

      Project.ping!(batch.project_id)
      status
    end
  end

  # Private function to handle retry logic with exponential backoff
  defp get_base(repo_conn, into_branch) do
    do_get_base(repo_conn, into_branch, 1_000, 5_000)
  end

  defp do_get_base(repo_conn, into_branch, current_delay, max_delay) do
    # Non fast forward errors sometimes occur because GitHub returns a stale commit
    # when we fetch the target branch. Usually, this is because the last batch succeeded,
    # but GitHub has not propagated that info to all its APIs yet,
    # so the stale commit is the one the last successful batch was pushed on top of.
    # Therefore we cache the last commit we received from GitHub in the process dictionary below,
    # and then if the next time we call the GitHub branch API we receive the same commit,
    # we retry the API call with an exponentially increasing delay, until max_delay is exceeded.
    last_commit = Process.get(:last_commit)

    result =
      GitHub.get_branch!(
        repo_conn,
        into_branch
      )

    if Application.get_env(:bors, :is_test) do
      Process.put(:last_commit, result.commit)
      result
    else
      case result do
        %{commit: ^last_commit} when current_delay <= max_delay ->
          Process.sleep(current_delay)
          do_get_base(repo_conn, into_branch, current_delay * 2, max_delay)

        %{commit: ^last_commit} ->
          # Exceeded max delay but commit unchanged
          Logger.warning(
            "get_base: exceeded max delay but commit unchanged: #{inspect(last_commit)}"
          )

          result

        res ->
          # Commit changed or first call
          # Note that we reset the last_commit to :nil if the batch fails;
          # see the :error case of complete_batch/3
          Process.put(:last_commit, res.commit)

          Logger.info(
            "get_base: commit changed: #{inspect(last_commit)}. current_delay was #{current_delay}."
          )

          res
      end
    end
  end

  defp start_waiting_merged_batch(_batch, [], _, _) do
    {:canceled, nil}
  end

  defp start_waiting_merged_batch(batch, patch_links, base, %{tree: tree}) do
    repo_conn = get_repo_conn(batch.project)
    patches = Enum.map(patch_links, & &1.patch)

    repo_conn
    |> Batcher.GetBorsToml.get("#{batch.project.staging_branch}.tmp")
    |> pull_blocked_dependents(repo_conn, batch, patch_links)
    |> case do
      {:pulled, state} ->
        {state, nil}

      {:ok, toml} ->
        parents =
          if toml.use_squash_merge do
            stmp = "#{batch.project.staging_branch}-squash-merge.tmp"
            GitHub.force_push!(repo_conn, base.commit, stmp)

            new_head =
              Enum.reduce_while(patch_links, base.commit, fn patch_link, prev_head ->
                Logger.debug("Patch Link #{inspect(patch_link)}")
                Logger.debug("Patch #{inspect(patch_link.patch)}")

                cpt =
                  case get_squash_pr_data(repo_conn, patch_link.patch, toml) do
                    {:ok,
                     %{
                       commit_message: commit_message,
                       source_sha: source_sha,
                       committer: committer
                     }} ->
                      Logger.info("Staging branch #{stmp}")
                      Logger.info("Commit sha #{source_sha}")

                      # Create a merge commit for each PR
                      # because each PR is merged on top of each other in stmp, we can verify against any merge conflicts
                      merge_commit =
                        GitHub.merge_branch!(
                          repo_conn,
                          %{
                            from: source_sha,
                            to: stmp,
                            commit_message:
                              "[ci skip][skip ci][skip netlify] -bors-staging-tmp-#{source_sha}"
                          }
                        )

                      Logger.info("Merge Commit #{inspect(merge_commit)}")

                      Logger.info("Previous Head #{inspect(prev_head)}")

                      # Then compress the merge commit into tree into a single commit
                      # append it to the previous commit
                      # Because the merges are iterative the contain *only* the changes from the PR vs the previous PR(or head)
                      case merge_commit do
                        :conflict ->
                          :conflict

                        _ ->
                          case GitHub.create_commit(
                                 repo_conn,
                                 %{
                                   tree: merge_commit.tree,
                                   parents: [prev_head],
                                   commit_message: commit_message,
                                   committer: committer
                                 }
                               ) do
                            {:ok, commit_sha} ->
                              commit_sha

                            {:error, :create_commit, status, _body, request_id} = error ->
                              Logger.warning(
                                "start_waiting_merged_batch: create_commit failed with status #{status}, request_id=#{inspect(request_id)}"
                              )

                              error

                            {:error, :create_commit} = error ->
                              Logger.warning("start_waiting_merged_batch: create_commit failed")
                              error
                          end
                      end

                    {:error, reason} = error ->
                      Logger.warning(
                        "start_waiting_merged_batch: unable to build squash commit metadata for PR #{patch_link.patch.pr_xref}: #{inspect(reason)}"
                      )

                      error
                  end

                Logger.info("Commit Sha #{inspect(cpt)}")

                case cpt do
                  :conflict ->
                    {:halt, :conflict}

                  {:error, _, _, _, _} = error ->
                    {:halt, error}

                  {:error, _} = error ->
                    {:halt, error}

                  commit_sha ->
                    {:cont, commit_sha}
                end
              end)

            GitHub.delete_branch!(repo_conn, stmp)

            case new_head do
              {:error, _, _, _, _} = error ->
                error

              {:error, _} = error ->
                error

              head ->
                [head]
            end
          else
            parents = [base.commit | Enum.map(patch_links, & &1.patch.commit)]
            parents
          end

        if toml.use_squash_merge do
          case parents do
            {:error, _, _, _, _} ->
              {:error, nil}

            {:error, _} ->
              {:error, nil}

            _ ->
              # This will avoid creating a merge commit, which is important since it will prevent
              # bors from polluting th git blame history with it's own name
              head = Enum.at(parents, 0)

              if head == :conflict do
                {:conflict, nil}
              else
                GitHub.force_push!(repo_conn, head, batch.project.staging_branch)
                setup_statuses(batch, toml)
                {:running, head}
              end
          end
        else
          commit_message =
            Batcher.Message.generate_commit_message(
              patch_links,
              toml.cut_body_after,
              gather_co_authors(batch, patch_links),
              toml.commit_title
            )

          head =
            GitHub.synthesize_commit!(
              repo_conn,
              %{
                branch: batch.project.staging_branch,
                tree: tree,
                parents: parents,
                commit_message: commit_message,
                committer: toml.committer
              }
            )

          setup_statuses(batch, toml)
          {:running, head}
        end

      {:error, message} ->
        message = Batcher.Message.generate_bors_toml_error(message)
        send_message(repo_conn, patches, {:config, message})
        {:error, nil}
    end
  end

  defp start_waiting_merged_batch(batch, patch_links, _base, :conflict) do
    project = batch.project
    repo_conn = get_repo_conn(project)
    patches = Enum.map(patch_links, & &1.patch)
    state = Divider.split_batch_with_conflicts(patch_links, batch)
    poll_after_delay(project)

    if state == :failed do
      # A single unmergeable PR is dropped. Flag it for a maintainer to
      # re-queue. The queue labels come off once the batch state is :conflict.
      Labeler.mark_awaiting_requeue(repo_conn, batch.into_branch, patches)

      # A terminal conflict cannot be bisected, and rebasing will not
      # resolve a member-versus-member clash. Drop the bundled patches'
      # held approvals and tell each bundle's members together, not per-PR.
      # Re-queueing needs a fresh r+ on every member, so a clean sibling's
      # r+ cannot silently re-queue the still-conflicting set. Keep the
      # retarget record intact for a later unlink to restore.
      {bundled, solo} = Enum.split_with(patches, &(&1.bundle_id != nil))
      send_message(repo_conn, solo, {:conflict, :failed, batch.into_branch})
      fail_bundles(repo_conn, bundled, &{:bundle_conflict, &1})
    else
      send_message(repo_conn, patches, {:conflict, state})
    end

    {:conflict, nil}
  end

  # At least one member's stored head no longer matches its live pull
  # request: a push arrived whose synchronize webhook was never processed.
  # Reconcile every member against GitHub — refresh the stale record and
  # drop that member's held approval, the two effects the missed webhook
  # would have had. Without the refresh, a fresh r+ preflights the stale
  # commit and races again; with it, the next r+ (and the delegation
  # merge-time gate) evaluates the real head. Members whose records are
  # accurate are left untouched. The batch stays failed either way:
  # nothing re-queues without a fresh r+.
  defp start_waiting_merged_batch(batch, patch_links, _base, :race) do
    project = batch.project
    repo_conn = get_repo_conn(project)
    patches = Enum.map(patch_links, & &1.patch)
    poll_after_delay(project)

    Enum.each(patches, &reconcile_raced_patch(repo_conn, project, &1))

    send_message(repo_conn, patches, :race)
    send_status(repo_conn, batch, :race)

    {:error, nil}
  end

  # The last look at each patch's dependencies before it builds, with the
  # configuration it builds with. The r+ check sees only the description and
  # the dependencies of that moment. Since then the description may have been
  # edited, a dependency reopened, or the patch re-queued by a split or a
  # cancel. A patch whose description now lists a dependency that blocks
  # leaves the batch with its bundle, and so does one whose dependencies
  # GitHub cannot say are closed: building it could merge it ahead of one.
  # Held approvals stay, since the next r+ checks again.
  #
  # The rest wait for the next poll: `staging.tmp` holds the patches that
  # left, so they are merged again without them.
  defp pull_blocked_dependents(
         {:ok, %{dependencies_keywords: keywords}} = toml,
         repo_conn,
         batch,
         patch_links
       )
       when is_list(keywords) do
    blocked =
      Enum.flat_map(patch_links, fn link ->
        case live_dependency_check(repo_conn, link.patch, keywords, batch.project.name) do
          :clear -> []
          {:blocked, refs} -> [{link, {:dependencies, refs}}]
          _error -> [{link, :dependencies_unknown}]
        end
      end)

    case blocked do
      [] ->
        toml

      blocked ->
        blocked_links = Enum.map(blocked, &elem(&1, 0))
        rest = Enum.reject(patch_links, &(&1 in blocked_links))
        {pulled, kept} = Bundles.split_pulled_by(blocked_links, rest)
        Enum.each(blocked_links ++ pulled, &Repo.delete!/1)

        send_status(repo_conn, batch.id, Enum.map(blocked_links ++ pulled, & &1.patch), :canceled)

        Enum.each(blocked, fn {link, reason} ->
          send_message(repo_conn, [link.patch], {:dropped_before_batch, reason})
        end)

        Enum.each(pulled, fn %{patch: patch} ->
          {cause, reason} = Enum.find(blocked, &(elem(&1, 0).patch.bundle_id == patch.bundle_id))
          send_message(repo_conn, [patch], {:bundle_pulled, cause.patch.pr_xref, reason})
        end)

        if kept == [] do
          {:pulled, :canceled}
        else
          # Nothing was pushed, so the next start can build on the base it saw.
          Process.put(:last_commit, nil)
          poll_after_delay(batch.project)
          {:pulled, :waiting}
        end
    end
  end

  defp pull_blocked_dependents(toml, _repo_conn, _batch, _patch_links), do: toml

  defp reconcile_raced_patch(repo_conn, project, patch) do
    case GitHub.get_pr(repo_conn, patch.pr_xref) do
      {:ok, %{head_sha: head_sha} = pr} when head_sha != patch.commit ->
        # A race means webhook delivery failed at least once. Recurring
        # warnings here mean it is broken; do not let this path heal that
        # silently.
        Logger.warning(
          "race: patch #{patch.id} (PR ##{patch.pr_xref}) had stale commit " <>
            "#{inspect(patch.commit)}, live head is #{inspect(head_sha)}; re-syncing"
        )

        Bundles.drop_held_approval(patch.id)
        resync_raced_patch(project, patch, pr)

      {:ok, _} ->
        :ok

      error ->
        Logger.warning(
          "race: could not reconcile patch #{patch.id} (PR ##{patch.pr_xref}): #{inspect(error)}"
        )
    end
  end

  # sync_patch upserts the author, so it needs the PR's user. A PR payload
  # without one shouldn't happen (GitHub reports deleted authors as "ghost"),
  # but do not let the recovery path crash the batcher over it.
  defp resync_raced_patch(project, _patch, %{user: user} = pr) when not is_nil(user) do
    Syncer.sync_patch(project.id, pr)
  end

  defp resync_raced_patch(_project, patch, _pr) do
    Logger.warning("race: PR ##{patch.pr_xref} has no user; skipping re-sync")
  end

  defp get_squash_pr_data(repo_conn, patch, toml) do
    with {:ok, commits} <- GitHub.get_pr_commits(repo_conn, patch.pr_xref),
         {:ok, pr} <- GitHub.get_pr(repo_conn, patch.pr_xref),
         {:ok, user_email, user_name} <- get_squash_author(repo_conn, pr) do
      commit_message =
        Batcher.Message.generate_squash_commit_message(
          pr,
          commits,
          user_email,
          user_name,
          toml.cut_body_after
        )

      {:ok,
       %{
         commit_message: commit_message,
         source_sha: pr.head_sha,
         committer: %{name: user_name, email: user_email}
       }}
    end
  end

  defp get_squash_author({token, _repo_xref}, pr) when not is_nil(pr.user) do
    case GitHub.get_user_by_login(token, pr.user.login) do
      {:ok, nil} ->
        {:ok, "#{pr.user.id}+#{pr.user.login}@users.noreply.github.com", pr.user.login}

      {:ok, user} ->
        user_email =
          if user.email != nil do
            user.email
          else
            "#{user.id}+#{user.login}@users.noreply.github.com"
          end

        user_name = user.name || user.login
        {:ok, user_email, user_name}

      {:error, _} = error ->
        error
    end
  end

  defp get_squash_author(_, _), do: {:error, :missing_pr_user}

  def gather_co_authors(batch, patch_links) do
    repo_conn = get_repo_conn(batch.project)

    patch_links
    |> Enum.map(& &1.patch.pr_xref)
    |> Enum.flat_map(&GitHub.get_pr_commits!(repo_conn, &1))
    |> Enum.map(&"#{&1.author_name} <#{&1.author_email}>")
    |> Enum.uniq()
  end

  # Write the batch's CI status rows and arm its timeout.
  #
  # A previous attempt may have left rows behind. This runs before the caller
  # commits the batch to `:running`, and several GitHub calls sit in between
  # (see start_waiting_batch/1: the staging.tmp delete, then a commit status
  # per patch). If the batcher dies in that window — a dyno restart, or
  # `delete_branch!` giving up — the batch stays `:waiting` with its statuses
  # already written. Re-inserting them would then violate
  # `statuses_identifier_batch_id_index` on *every* later poll, wedging the
  # batch until something deleted it. So clear the batch's rows first and
  # rewrite them, in one transaction: either the batch comes out armed, or
  # nothing changed. Rows from an abandoned attempt describe a staging commit
  # that no longer exists, so dropping them is the correct reading — the same
  # thing put_incomplete_on_hold/2 does when it re-queues a running batch.
  defp setup_statuses(batch, toml) do
    now = DateTime.to_unix(DateTime.utc_now(), :second)

    {:ok, _} =
      Repo.transaction(fn ->
        batch.id
        |> Status.all_for_batch()
        |> Repo.delete_all()

        toml.status
        |> Enum.map(
          &%Status{
            batch_id: batch.id,
            identifier: &1,
            url: nil,
            state: :running
          }
        )
        |> Enum.each(&Repo.insert!/1)

        batch
        |> Batch.changeset(%{timeout_at: now + toml.timeout_sec})
        |> Repo.update!()
      end)

    :ok
  end

  defp poll_running_batch(batch) do
    repo_conn = get_repo_conn(batch.project)

    case GitHub.get_commit_status(repo_conn, batch.commit) do
      {:ok, statuses} ->
        statuses
        |> Enum.each(fn {identifier, state} ->
          batch.id
          |> Status.get_for_batch(identifier)
          |> Repo.update_all(set: [state: state, identifier: identifier])
        end)

        maybe_complete_batch(batch)

      error when is_tuple(error) and tuple_size(error) >= 2 and elem(error, 0) == :error ->
        Logger.warning(
          "poll_running_batch: get_commit_status failed for batch #{batch.id} commit #{batch.commit}: #{inspect(error)}"
        )

        now = DateTime.to_unix(DateTime.utc_now(), :second)

        batch
        |> Batch.changeset(%{last_polled: now})
        |> Repo.update!()
    end
  end

  defp maybe_complete_batch(batch) do
    statuses = Repo.all(Status.all_for_batch(batch.id))
    initial_status = Batcher.State.summary_database_statuses(statuses)
    now = DateTime.to_unix(DateTime.utc_now(), :second)
    repo_conn = get_repo_conn(batch.project)

    next_status =
      if initial_status != :running do
        # some repositories require an OK status to push
        send_status(repo_conn, batch, :ok)
        # need to change status (could go from :ok to :error if non-ff push)
        maybe_completed_status = complete_batch(initial_status, batch, statuses)
        # status can change so send_status should come after complete_batch
        send_status(repo_conn, batch, maybe_completed_status)
        Project.ping!(batch.project_id)
        maybe_completed_status
      else
        initial_status
      end

    batch
    |> Batch.changeset(%{state: next_status, last_polled: now})
    |> Repo.update!()

    send_zulip(batch, next_status)

    if next_status != :running do
      # A successful merge deliberately leaves the PR's labels untouched: the PR
      # closes, so `ready-to-merge` / `bors-staging` (and `delegated`) freeze as a
      # best-effort historical record of how it merged. Only a failure — which
      # leaves the PR open — reconciles its queue labels off (`awaiting-requeue`
      # for a terminal build failure is set separately in complete_batch(:error)).
      if next_status != :ok do
        patches = batch.id |> Patch.all_for_batch() |> Repo.all()
        Labeler.reconcile_queue(repo_conn, batch.into_branch, patches)
      end

      poll_(batch.project_id)
    end
  end

  @spec complete_batch(Status.state(), Batch.t(), [Status.t()]) :: Batch.state()
  defp complete_batch(:ok, batch, statuses) do
    case draft_patches(batch) do
      [] -> push_completed_batch(batch, statuses)
      drafts -> abort_draft_merge(batch, drafts)
    end
  end

  defp complete_batch(:error, batch, statuses) do
    project = batch.project
    repo_conn = get_repo_conn(project)
    erred = Enum.filter(statuses, &(&1.state == :error))

    patch_links =
      batch.id
      |> LinkPatchBatch.from_batch()
      |> Repo.all()

    patches = Enum.map(patch_links, & &1.patch)
    state = Divider.split_batch(patch_links, batch)

    # The batch failed, so it's OK to push the next batch on top of the same commit we saw
    # see do_get_base/4
    Process.put(:last_commit, nil)

    if state == :retrying do
      poll_after_delay(project)
      send_message(repo_conn, patches, {state, erred})
    else
      # Terminal failure: the PR is dropped and needs a maintainer to
      # re-queue it. Flag it. The queue labels are taken off once the batch
      # state is committed to :error.
      Labeler.mark_awaiting_requeue(repo_conn, batch.into_branch, patches)

      # A bundle cannot be bisected to find a culprit. Drop the bundled
      # patches' held approvals (like a solo PR loses its r+) and tell each
      # bundle's members together, not per-PR text. Every member then needs
      # a fresh r+. Re-running requires re-reviewing the fixed pull request.
      # The bundle is not dissolved and bases stay retargeted, so the
      # retargeting record stays intact for a later unlink to restore.
      {bundled, solo} = Enum.split_with(patches, &(&1.bundle_id != nil))
      send_message(repo_conn, solo, {state, erred})
      fail_bundles(repo_conn, bundled, &{:bundle_failed, &1, erred})
    end

    :error
  end

  # The last gate before the push. A draft is not supposed to reach a batch —
  # `Command.run/1` refuses `r+` on one, and converting to draft cancels the
  # batch — but both hang on a webhook, and nothing between here and the merge
  # re-checks. `Divider`'s mergeability check is only reached once a batch has
  # already failed.
  defp draft_patches(batch) do
    repo_conn = get_repo_conn(batch.project)

    batch.id
    |> Patch.all_for_batch()
    |> Repo.all()
    |> Enum.sort_by(& &1.pr_xref)
    |> Enum.filter(&draft_at_merge?(repo_conn, &1))
  end

  # The synced column catches a draft event whose cleanup did not run; the live
  # read catches a delivery bors never received at all. A failed read falls
  # back to the column rather than holding up the merge over an API blip.
  #
  # The catch-all is load-bearing, not defensive padding. `GitHub.get_pr/2`
  # reports failure in three different shapes: `{:error, :get_pr, status,
  # pr_xref}` from the real server on any non-200, and
  # `{:error, :github_call_timeout, :get_pr}` /
  # `{:error, :github_call_exit, :get_pr, reason}` when the GitHub GenServer
  # is wedged. Only `ServerMock` returns a bare `{:error, :get_pr}`, so a
  # narrow `{:error, _}` clause type-checks against the tests and raises
  # `CaseClauseError` in production — inside the poll that is about to push,
  # which takes the batcher down and lets the registry bin the project's whole
  # queue. Match `reconcile_raced_patch/3` and swallow every shape.
  defp draft_at_merge?(repo_conn, patch) do
    case GitHub.get_pr(repo_conn, patch.pr_xref) do
      {:ok, pr} ->
        pr.draft

      error ->
        Logger.warning(
          "draft_at_merge?: get_pr failed for patch #{patch.id} (PR ##{patch.pr_xref}): " <>
            "#{inspect(error)}; falling back to synced is_draft=#{patch.is_draft}"
        )

        patch.is_draft
    end
  end

  # Drop the drafts and re-queue the rest, the way canceling one patch out of a
  # running batch does. Only the draft is at fault, and bors knows exactly
  # which one, so nothing else in the batch should have to be re-approved.
  defp abort_draft_merge(batch, drafts) do
    project = batch.project
    repo_conn = get_repo_conn(project)

    patch_links = batch.id |> LinkPatchBatch.from_batch() |> Repo.all()
    patches = Enum.map(patch_links, & &1.patch)
    draft_ids = MapSet.new(drafts, & &1.id)

    # A draft takes its bundle with it: linked patches merge together or not
    # at all.
    dropped_ids =
      drafts
      |> Enum.flat_map(&Bundles.member_ids(patch_links, &1.id))
      |> MapSet.new()

    {dropped, kept} = Enum.split_with(patches, &MapSet.member?(dropped_ids, &1.id))
    kept_links = Enum.reject(patch_links, &MapSet.member?(dropped_ids, &1.patch_id))

    # Nothing was pushed, so the next batch can build on the commit we saw.
    Process.put(:last_commit, nil)

    if kept_links != [] do
      Divider.clone_batch(kept_links, project.id, batch.into_branch)
      poll_after_delay(project)
      send_message(repo_conn, kept, {:canceled, :retrying})
    end

    # The drafts are dropped for good: re-queueing one would only stop here
    # again. They need a fresh r+ after being marked ready for review.
    Bundles.drop_held_approvals(dropped)
    Labeler.mark_awaiting_requeue(repo_conn, batch.into_branch, dropped)
    send_message(repo_conn, drafts, :draft_dropped_from_batch)

    siblings = Enum.reject(dropped, &MapSet.member?(draft_ids, &1.id))
    send_bundle_pulled(repo_conn, siblings, drafts, :draft)

    :canceled
  end

  defp push_completed_batch(batch, statuses) do
    project = batch.project
    repo_conn = get_repo_conn(project)

    {_, toml} =
      case Batcher.GetBorsToml.get(repo_conn, "#{batch.project.staging_branch}") do
        {:error, :fetch_failed} ->
          Batcher.GetBorsToml.get(repo_conn, "#{batch.project.staging_branch}.tmp")

        {:ok, x} ->
          {:ok, x}
      end

    push_result =
      push_with_retry(
        repo_conn,
        batch.commit,
        batch.into_branch
      )

    push_status =
      case push_result do
        {:error, :push, 422, raw_error_content} ->
          cond do
            String.contains?(raw_error_content, "Update is not a fast forward") ->
              {:non_ff}

            true ->
              {:unknown_failure, 422, raw_error_content}
          end

        {:error, _, status_code, raw_error_content} ->
          {:unknown_failure, status_code, raw_error_content}

        {:ok, _} ->
          {:success}
      end

    patches =
      batch.id
      |> Patch.all_for_batch()
      |> Repo.all()

    case push_status do
      {:success} ->
        # The bundle (if any) has merged. Drop held approvals so a future
        # run needs fresh r+. Forget the retargeting record so a later unlink
        # does not try to restore a base whose changes are now merged.
        Bundles.drop_held_approvals(patches)
        Bundles.forget_retargeting(patches)

        if toml.use_squash_merge do
          Enum.each(patches, fn patch ->
            send_message(repo_conn, [patch], {:merged, :squashed, batch.into_branch, statuses})
            %BorsNG.GitHub.Pr{} = pr = GitHub.get_pr!(repo_conn, patch.pr_xref)
            pr = %{pr | state: :closed, title: "[Merged by Bors] - #{pr.title}"}
            GitHub.update_pr!(repo_conn, pr)
          end)
        else
          send_message(repo_conn, patches, {:succeeded, statuses})
        end

        :ok

      {:non_ff} ->
        # retry the complete batch (no bisect required as build passed all statuses)
        patch_links =
          batch.id
          |> LinkPatchBatch.from_batch()
          |> Repo.all()

        Divider.clone_batch(patch_links, project.id, batch.into_branch)
        poll_after_delay(project)

        # send appropriate message to failed patches
        send_message(repo_conn, patches, {:push_failed_non_ff, batch.into_branch})

        :error

      {:unknown_failure, status_code, raw_error_content} ->
        # Don't retry the batch. Something is preventing this batch from merging
        # and it's unlikely us retrying would change that.

        # send appropriate message to failed patches
        send_message(
          repo_conn,
          patches,
          {:push_failed_unknown_failure, batch.into_branch, status_code, raw_error_content}
        )

        # This is terminal for a bundle too: drop the held approvals so a
        # sibling's stale approval cannot re-queue the set on one fresh r+.
        # The diagnostic message above already went to every member.
        Bundles.drop_held_approvals(patches)

        # The build passed but the push to the base branch failed unrecoverably
        # and we don't re-queue, so the PR is dropped and needs a maintainer to
        # put it back on. `ready-to-merge` / `bors-staging` come off in
        # maybe_complete_batch once the batch state is committed to :error.
        Labeler.mark_awaiting_requeue(repo_conn, batch.into_branch, patches)

        :error
    end
  end

  # Terminal-failure handling for the bundled patches of a batch: drop every
  # member's held approval, so a sibling's stale approval cannot re-queue a
  # failed set on one fresh r+, and message each bundle's members together.
  # Grouped by bundle so this stays correct even if a terminally-failed batch
  # ever holds more than one bundle (today the divider returns a terminal
  # state only for a single unit).
  defp fail_bundles(_repo_conn, [], _message_fun), do: :ok

  defp fail_bundles(repo_conn, bundled, message_fun) do
    Bundles.drop_held_approvals(bundled)

    bundled
    |> Enum.group_by(& &1.bundle_id)
    |> Enum.each(fn {_bundle_id, members} ->
      xrefs = members |> Enum.map(& &1.pr_xref) |> Enum.sort()
      send_message(repo_conn, members, message_fun.(xrefs))
    end)
  end

  # A delay has been observed between Bors sending the Status change
  # and GitHub allowing a Status-bearing commit to be pushed to master.
  # As a workaround, retry with exponential backoff.
  # This should retry *nine times*, by the way.
  defp push_with_retry(repo_conn, commit, into_branch, timeout \\ 40) do
    result =
      GitHub.push(
        repo_conn,
        commit,
        into_branch
      )

    if Application.get_env(:bors, :is_test) do
      result
    else
      case result do
        {:ok, _} ->
          Logger.info("push_with_retry: succeeded when timeout was #{timeout}")
          result

        _ when timeout >= 20_480 ->
          Logger.warning("push_with_retry: failed when timeout was #{timeout}")
          result

        _ ->
          Process.sleep(timeout)
          push_with_retry(repo_conn, commit, into_branch, timeout * 2)
      end
    end
  end

  defp timeout_batch(batch) do
    project = batch.project
    repo_conn = get_repo_conn(project)

    patch_links =
      batch.id
      |> LinkPatchBatch.from_batch()
      |> Repo.all()

    patches = Enum.map(patch_links, & &1.patch)
    state = Divider.split_batch(patch_links, batch)

    if state == :retrying do
      poll_after_delay(project)
      send_message(repo_conn, patches, {:timeout, state})
    else
      # Terminal failure: the PRs are dropped and need a maintainer to put
      # them back on the queue, so flag them before the queue reconcile below
      # takes `ready-to-merge` / `bors-staging` off.
      Labeler.mark_awaiting_requeue(repo_conn, batch.into_branch, patches)

      # A timed-out bundle fails as one unit, same as a build failure or
      # conflict: drop the held approvals so a sibling's stale approval
      # cannot re-queue the set on one fresh r+.
      {bundled, solo} = Enum.split_with(patches, &(&1.bundle_id != nil))
      send_message(repo_conn, solo, {:timeout, state})
      fail_bundles(repo_conn, bundled, &{:bundle_timeout, &1})
    end

    batch
    |> Batch.changeset(%{state: :error})
    |> Repo.update!()

    send_zulip(batch, :error)

    Project.ping!(project.id)

    send_status(repo_conn, batch, :timeout)

    # The batch is no longer :running, so its patches are off the queue. A
    # :retrying bisect re-queued its halves into fresh :waiting batches, which
    # this reconcile sees and keeps labeled. Mirrors maybe_complete_batch.
    Labeler.reconcile_queue(repo_conn, batch.into_branch, patches)
  end

  defp cancel_patch(nil, _, _), do: :ok

  defp cancel_patch(batch, patch_id, reason) do
    cancel_patch(batch, patch_id, batch.state, reason)
    Project.ping!(batch.project_id)
  end

  defp cancel_patch(batch, patch_id, :running, reason) do
    project = batch.project

    patch_links =
      batch.id
      |> LinkPatchBatch.from_batch()
      |> Repo.all()

    patches = Enum.map(patch_links, & &1.patch)

    # Canceling a bundled patch cancels its whole bundle. Linked patches
    # merge together or not at all.
    canceled_ids = Bundles.member_ids(patch_links, patch_id)

    uncanceled_patch_links =
      Enum.reject(patch_links, &(&1.patch_id in canceled_ids))

    state =
      case uncanceled_patch_links do
        [] -> :failed
        _ -> :retrying
      end

    batch
    |> Batch.changeset(%{state: :canceled})
    |> Repo.update!()

    send_zulip(batch, :canceled)

    repo_conn = get_repo_conn(project)

    if state == :retrying do
      Divider.clone_batch(uncanceled_patch_links, project.id, batch.into_branch)

      uncanceled_patches =
        Enum.reject(
          patches,
          &(&1.id in canceled_ids)
        )

      send_message(repo_conn, uncanceled_patches, {:canceled, :retrying})
    end

    canceled_patch = Enum.find(patches, &(&1.id == patch_id))
    siblings = Enum.filter(patches, &(&1.id in canceled_ids and &1.id != patch_id))

    send_message(repo_conn, [canceled_patch], {:canceled, :failed, reason})
    send_message(repo_conn, siblings, {:bundle_pulled, canceled_patch.pr_xref, reason})

    send_status(repo_conn, batch, :canceled)

    # The canceled patch (and its bundle) leave the queue. Any uncanceled
    # patches were re-queued into a fresh batch above, so reconcile reflects both.
    Labeler.reconcile_queue(repo_conn, batch.into_branch, patches)
  end

  defp cancel_patch(batch, patch_id, _state, reason) do
    project = batch.project

    patch_links =
      batch.id
      |> LinkPatchBatch.from_batch()
      |> Repo.all()

    # Canceling a bundled patch pulls its whole bundle from the waiting batch.
    # All members leave together.
    canceled_ids = Bundles.member_ids(patch_links, patch_id)

    canceled_links = Enum.filter(patch_links, &(&1.patch_id in canceled_ids))
    Enum.each(canceled_links, &Repo.delete!/1)

    if Batch.is_empty(batch.id, Repo) do
      Repo.delete!(batch)
    end

    canceled_patches = Enum.map(canceled_links, & &1.patch)
    patch = Repo.get!(Patch, patch_id)
    siblings = Enum.reject(canceled_patches, &(&1.id == patch_id))
    repo_conn = get_repo_conn(project)
    send_status(repo_conn, batch.id, canceled_patches, :canceled)
    send_message(repo_conn, [patch], {:canceled, :failed, reason})
    send_message(repo_conn, siblings, {:bundle_pulled, patch.pr_xref, reason})

    # The patches have been removed from their waiting batch, so they are off
    # the queue.
    Labeler.reconcile_queue(repo_conn, batch.into_branch, canceled_patches)
  end

  defp patch_preflight(repo_conn, patch) do
    if Patch.ci_skip?(patch) do
      {:error, :ci_skip}
    else
      toml =
        Batcher.GetBorsToml.get(
          repo_conn,
          patch.commit
        )

      patch_preflight(repo_conn, patch, toml)
    end
  end

  defp patch_preflight(_repo_conn, _patch, {:error, _}) do
    {:ok, nil}
  end

  defp patch_preflight(repo_conn, patch, {:ok, toml}) do
    Delegation.reconcile_default_expiry(patch)

    with {:ok, labels} <- GitHub.get_labels(repo_conn, patch.pr_xref),
         {:ok, block_check} <- block_check(repo_conn, patch, labels, toml),
         {:ok, github_commit_statuses} <- GitHub.get_commit_status(repo_conn, patch.commit),
         {:ok, reviews} <- GitHub.get_reviews(repo_conn, patch.pr_xref),
         {:ok, commit_reviews} <- maybe_get_commit_reviews(repo_conn, patch, toml) do
      pr_status_mapset = MapSet.new(toml.pr_status)

      no_error_status =
        github_commit_statuses
        |> Enum.filter(fn {_, status} -> status == :error end)
        |> Enum.map(fn {context, _} -> context end)
        |> MapSet.new()
        |> MapSet.disjoint?(pr_status_mapset)

      no_waiting_status =
        github_commit_statuses
        |> Enum.filter(fn {_, status} -> status == :running end)
        |> Enum.map(fn {context, _} -> context end)
        |> MapSet.new()
        |> MapSet.disjoint?(pr_status_mapset)

      # We wait to have all required pr statuses set.
      no_unset_status =
        github_commit_statuses
        |> Enum.filter(fn {context, _} -> MapSet.member?(pr_status_mapset, context) end)
        |> Enum.count() == Enum.count(pr_status_mapset)

      code_owners_approved = check_code_owner(repo_conn, patch, toml)

      # fetching all reviews even when up_to_date_approvals is on to catch cases of rejected reviews.
      passed_review = reviews |> reviews_status(toml)

      passed_up_to_date_review =
        if toml.required_approvals && toml.up_to_date_approvals do
          commit_reviews |> reviews_status(toml)
        else
          :sufficient
        end

      Logger.info(
        "Code review status: Block Check #{inspect(block_check)} Passed Status: #{no_error_status and no_waiting_status and no_unset_status} Passed Review: #{passed_review} CODEOWNERS: #{code_owners_approved} Passed Up-To-Date Review: #{passed_up_to_date_review}"
      )

      case {block_check, no_error_status, no_waiting_status, no_unset_status, passed_review,
            code_owners_approved, passed_up_to_date_review} do
        {:ok, true, true, true, :sufficient, true, :sufficient} -> {:ok, toml.max_batch_size}
        {blocked, _, _, _, _, _, _} when blocked != :ok -> {:error, blocked}
        {_, _, _, _, :insufficient, _, _} -> {:error, :insufficient_approvals}
        {_, _, _, _, :failed, _, _} -> {:error, :blocked_review}
        {_, _, _, _, _, false, _} -> {:error, :missing_code_owner_approval}
        {_, false, _, _, _, _, _} -> {:error, :pr_status}
        {_, _, false, _, _, _, _} -> {:waiting, toml}
        {_, _, _, false, _, _, _} -> {:waiting, toml}
        {_, _, _, _, _, _, :insufficient} -> {:error, :insufficient_up_to_date_approvals}
      end
    else
      error when is_tuple(error) and tuple_size(error) >= 2 and elem(error, 0) == :error ->
        Logger.warning(
          "patch_preflight: transient GitHub read failure for patch #{patch.id}: #{inspect(error)}"
        )

        {:waiting, toml}
    end
  end

  # `:ok`, or the preflight error a label or a dependency causes. A block label
  # always blocks. With `[dependencies]`, so does a dependency the description
  # lists that is open and outside the patch's bundle (see `Dependencies`). The
  # description is read from GitHub, so an edit counts at once. When GitHub
  # cannot say whether a dependency is closed, the patch waits, as it does for
  # any read that fails.
  defp block_check(repo_conn, patch, labels, toml) do
    cond do
      not MapSet.disjoint?(MapSet.new(labels), MapSet.new(toml.block_labels)) ->
        {:ok, :blocked_labels}

      is_nil(toml.dependencies_keywords) ->
        {:ok, :ok}

      true ->
        project = Repo.get!(Project, patch.project_id)

        case live_dependency_check(repo_conn, patch, toml.dependencies_keywords, project.name) do
          :clear -> {:ok, :ok}
          {:blocked, refs} -> {:ok, {:blocked_dependencies, refs}}
          error -> error
        end
    end
  end

  # `Dependencies.check/5` on the description as GitHub has it now, which an
  # edit webhook not yet handled (or handled out of order) cannot make stale.
  defp live_dependency_check(repo_conn, patch, keywords, repo_name) do
    with {:ok, pr} <- GitHub.get_pr(repo_conn, patch.pr_xref) do
      Dependencies.check(repo_conn, patch, pr.body, keywords, repo_name)
    end
  end

  defp maybe_get_commit_reviews(repo_conn, patch, toml) do
    if toml.required_approvals && toml.up_to_date_approvals do
      GitHub.get_commit_reviews(repo_conn, patch.pr_xref, patch.commit)
    else
      {:ok, nil}
    end
  end

  # `patch` is the row as this poll read it, and `armed` the patch the wait
  # began with, which the next poll carries with the approval's mark.
  defp continue_prerun(repo_conn, approval, mark, armed, patch, try_num) do
    case patch_preflight(repo_conn, patch) do
      # A poll armed for a member with a held approval reads the approval
      # back from the row when it fires. An r- during the wait ends the loop.
      # The bundle's activation checks its giver.
      {:ok, max_batch_size} when approval == :held_approval ->
        case patch.bundle_reviewer do
          nil ->
            Logger.info("Patch #{patch.id} no longer holds an approval, exiting prerun poll")

          reviewer ->
            activate(
              reviewer,
              patch.bundle_approver_id,
              patch,
              armed.into_branch,
              max_batch_size
            )
        end

      {:ok, max_batch_size} ->
        activate_given(repo_conn, approval, patch, armed.into_branch, max_batch_size)

      {:waiting, toml} ->
        handle_waiting_preflight(repo_conn, approval, armed, try_num, toml, mark)

      {:error, message} ->
        send_message(repo_conn, [patch], {:preflight, message})
    end
  end

  # Whether the wait for an approval of `armed`, the patch as it was
  # when the wait began, goes on now that the row is `current`. The patch is
  # in no batch, so the cancel that a push or a `bors r-` casts finds nothing
  # to cancel, and the poll checks for itself:
  #
  # - A `bors r-` logged after the wait's approval ends the wait, as do a
  #   close and a draft, which end the approval as it does (even if the pull
  #   request was reopened or made ready for review again). Nothing logged
  #   after them undoes that: an approval given again is queued, or waits,
  #   on its own, and one that bors refuses leaves nothing to queue, as it
  #   would with no wait before it. `mark` is where the log stood when the
  #   approval was given (`Logging.withdrawn_since?/2`); a wait with none
  #   ends on a withdrawal only when it is the log's last approval or
  #   withdrawal.
  # - An approval given again at another head ends the wait in favour of
  #   that approval's own wait. This and the above are read from the log,
  #   and say nothing.
  # - The approval in force is the last one logged: one given since by
  #   another person, at the same head and for the same base, replaces the
  #   wait's, and ends the wait in favour of its own, saying nothing. If that
  #   person may no longer approve when the statuses come, nothing is
  #   queued, and its wait says so (`activate_given/5`): the pull request
  #   needs a fresh `bors r+`. Who gave each is compared only when both are
  #   known: a wait with no giver, or an entry with no user, goes on. A
  #   retry repeats an approval in its giver's name and is logged as a
  #   retry, so the giver of its wait is the last approval's.
  # - A push since ends it: the approval is of the head the wait began at,
  #   and a new head needs a new approval, as a push cancels a queued patch.
  # - A change of base by a person since ends it: the approval is of the
  #   pull request into the base it had. An approval given again for the new
  #   base ends it in favour of that approval's own wait, and says nothing.
  #   A base that bors moved for the patch's bundle ends nothing.
  #
  # The log's last approval is for the wait's base when `armed` has that
  # base as `Patch.is_base/2` has it: its own, or the one bors moved it from.
  # So a retry that repeats an approval given before bors moved the base,
  # whose wait begins with the base bors moved it to, waits on.
  #
  # A held bundle approval is read from the row (`continue_prerun/6`), which
  # a push, an r- or a person's change of base clears.
  #
  # A giver who may no longer approve the pull request ends the wait too,
  # when the statuses have come (`activate_given/5`).
  defp prerun_wait(approval, mark, armed, current) do
    armed_commit = armed.commit
    armed_base = armed.into_branch
    head = current.commit

    giver =
      case approval do
        {_reviewer, approver_id} -> approver_id
        :held_approval -> nil
      end

    last_approval =
      if approval != :held_approval, do: Logging.last_approval(current), else: nil

    withdrawn = is_integer(mark) and Logging.withdrawn_since?(current, mark)

    case last_approval do
      _ when withdrawn ->
        {:ended, :withdrawn}

      :withdrawn ->
        {:ended, :withdrawn}

      {:approved, c, _, _} when is_binary(c) and c != armed_commit ->
        {:ended, :approved_again}

      {:approved, _, b, _}
      when is_binary(b) and is_binary(armed_base) and not Patch.is_base(armed, b) ->
        {:ended, :approved_again}

      {:approved, _, _, u} when is_integer(u) and is_integer(giver) and u != giver ->
        {:ended, :approved_again}

      _ when head != armed_commit ->
        {:ended, :pushed}

      _ when is_binary(armed_base) and not Patch.is_base(current, armed_base) ->
        {:ended, :retargeted}

      _ ->
        :go_on
    end
  end

  defp handle_waiting_preflight(repo_conn, approval, patch, try_num, toml, mark) do
    prerun_timeout_sec =
      case toml do
        nil -> 30 * 60
        x -> x.prerun_timeout_sec
      end

    prerun_timeout_ms = prerun_timeout_sec * 1000
    elapsed = try_num * @prerun_poll_period

    cond do
      prerun_timeout_sec == 0 ->
        send_message(repo_conn, [patch], {:preflight, :timeout})

      elapsed > prerun_timeout_ms ->
        send_message(repo_conn, [patch], {:preflight, :timeout})

      true ->
        # Tell the user once, when the poll loop is armed. Later iterations
        # re-poll silently: one comment per minute until the timeout is spam.
        if try_num == 0 do
          send_message(repo_conn, [patch], {:preflight, :waiting})
        end

        Logger.info("Start Poll Patch #{patch.id} prerun")

        Process.send_after(
          self(),
          {:prerun_poll, try_num + 1, {approval, patch, mark}},
          @prerun_poll_period
        )
    end
  end

  defp check_code_owner(repo_conn, patch, toml) do
    if !toml.use_codeowners do
      true
    else
      Logger.info("Checking code owners")

      code_owner_result =
        try do
          Batcher.GetCodeOwners.get(repo_conn, patch.into_branch)
        rescue
          error ->
            {:error, {:codeowners_exception, error}}
        catch
          kind, reason ->
            {:error, {:codeowners_catch, kind, reason}}
        end

      case code_owner_result do
        {:ok, code_owner} ->
          Logger.info("CODEOWNERS file #{inspect(code_owner)}")

          case GitHub.get_pr_files(repo_conn, patch.pr_xref) do
            {:ok, files} ->
              Logger.info("Files found: #{inspect(files)}")

              required_reviews = BorsNG.CodeOwnerParser.list_required_reviews(code_owner, files)

              passed_review =
                repo_conn
                |> GitHub.get_reviews!(patch.pr_xref)

              Logger.info("Passed reviews: #{inspect(passed_review)}")

              # Convert the list of required reviewers into a list of true/false
              # true indicates that the reviewers requirement was satisfied,
              # false if it is open
              approved_reviews =
                Enum.map(required_reviews, fn x ->
                  # Convert a list of OR reviewers into a true or false
                  Enum.any?(x, fn required ->
                    if String.contains?(required, "/") do
                      # Remove leading @ for team name
                      # Split into org name and team name
                      [org_name, team_name | _] =
                        String.slice(required, 1, String.length(required) - 1)
                        |> String.split("/")

                      # Loop through reviewers, if they on the team accept their approval
                      team_approved =
                        Enum.any?(passed_review["approvers"], fn username ->
                          GitHub.belongs_to_team?(repo_conn, org_name, team_name, username)
                        end)

                      Logger.info("Approved: #{inspect(team_approved)}")
                      team_approved
                    else
                      Enum.any?(passed_review["approvers"], fn username ->
                        String.slice(required, 1, String.length(required) - 1) == username
                      end)
                    end
                  end)
                end)

              code_owner_approval = Enum.reduce(approved_reviews, true, fn x, acc -> x && acc end)

              Logger.info("Approved reviews: #{inspect(approved_reviews)}")
              Logger.info("Code Owner approval: #{inspect(code_owner_approval)}")

              code_owner_approval

            {:error, :get_pr_files, status, _} ->
              Logger.warning(
                "check_code_owner: get_pr_files failed for PR #{patch.pr_xref} with status #{status}"
              )

              false

            {:error, :get_pr_files} ->
              Logger.warning("check_code_owner: get_pr_files failed for PR #{patch.pr_xref}")
              false
          end

        {:error, reason} ->
          Logger.warning(
            "check_code_owner: failed to fetch/parse CODEOWNERS for branch #{patch.into_branch}: #{inspect(reason)}"
          )

          false
      end
    end
  end

  @spec reviews_status(map, Batcher.BorsToml.t()) :: :sufficient | :failed | :insufficient
  defp reviews_status(reviews, toml) do
    failed = Map.fetch!(reviews, "CHANGES_REQUESTED")
    approvals = Map.fetch!(reviews, "APPROVED")

    review_required? = is_integer(toml.required_approvals)
    approvals_needed = (review_required? && toml.required_approvals) || 0
    approved? = approvals >= approvals_needed
    failed? = failed > 0

    cond do
      # NOTE: A way to disable the code reviewing behaviour was requested on #587.
      #   As such, we only apply the reviewing rules if, on bors, the config
      #   `required_approvals` is present and an integer.
      not review_required? ->
        :sufficient

      failed? ->
        :failed

      approved? ->
        :sufficient

      review_required? ->
        :insufficient
    end
  end

  @doc """
  Find a waiting batch to add patches to, or create one. `capacity` is the
  number of patches to insert: 1 for a solo patch, the member count for a
  bundle. A batch is reused only if all patches fit within max_batch_size.
  """
  def get_new_batch(max_batch_size, project_id, into_branch, priority, force) do
    get_new_batch(max_batch_size, project_id, into_branch, priority, force, 1)
  end

  def get_new_batch(_max_batch_size, project_id, into_branch, priority, true, _capacity) do
    {Repo.insert!(Batch.new(project_id, into_branch, priority)), true}
  end

  # A bundle that fills or exceeds max_batch_size cannot share a batch with
  # anything else and cannot be split, so it gets its own batch.
  def get_new_batch(max_batch_size, project_id, into_branch, priority, _force, capacity)
      when is_integer(max_batch_size) and capacity >= max_batch_size do
    {Repo.insert!(Batch.new(project_id, into_branch, priority)), true}
  end

  def get_new_batch(max_batch_size, project_id, into_branch, priority, _force, capacity) do
    Batch
    |> where([b], b.project_id == ^project_id)
    |> where([b], b.state == ^:waiting)
    |> where([b], b.into_branch == ^into_branch)
    |> where([b], b.priority == ^priority)
    |> apply_max_batch_size(max_batch_size, capacity)
    |> order_by([b], desc: b.updated_at)
    |> Repo.all()
    |> Enum.reject(fn b ->
      Repo.all(LinkPatchBatch.from_batch(b.id))
      |> Enum.any?(fn l ->
        Repo.get!(Patch, l.patch_id).is_single
      end)
    end)
    |> Enum.take(1)
    |> case do
      [batch] -> {batch, false}
      _ -> get_new_batch(max_batch_size, project_id, into_branch, priority, true, capacity)
    end
  end

  defp apply_max_batch_size(query, nil, _capacity) do
    query
  end

  defp apply_max_batch_size(query, n, capacity) do
    # The batch may take `capacity` more patches without exceeding the limit.
    room = n - capacity

    query
    |> join(:inner, [b], p in assoc(b, :patches))
    |> having([b, p], count(p.id) <= ^room)
    |> group_by([b], b.id)
  end

  defp raise_batch_priority(%Batch{priority: old_priority} = batch, priority)
       when old_priority < priority do
    project = Repo.get!(Project, batch.project_id)

    batch =
      batch
      |> Batch.changeset_raise_priority(%{priority: priority})
      |> Repo.update!()

    put_incomplete_on_hold(get_repo_conn(project), batch)
  end

  defp raise_batch_priority(_, _) do
    :ok
  end

  defp send_message(repo_conn, patches, message) do
    body = Batcher.Message.generate_message(message, bundle_page_url(patches))

    case body do
      nil ->
        :ok

      _ ->
        Enum.each(patches, fn patch ->
          case GitHub.post_comment(repo_conn, patch.pr_xref, body) do
            :ok ->
              :ok

            err ->
              Logger.warning(
                "send_message: failed to post comment for patch #{patch.id}: #{inspect(err)}"
              )
          end
        end)
    end
  end

  # All members of a bundle share a bundle_id, so the first patch's is
  # representative of the group send_message posts to.
  # Tell each sibling pulled out of a batch which member took its bundle with
  # it. One comment per *sibling*, not per cause: a bundle can lose two
  # members at once, and a sibling that hears twice learns nothing the second
  # time. `causes` is ordered, so the named member is deterministic.
  defp send_bundle_pulled(repo_conn, pulled, causes, reason) do
    Enum.each(pulled, fn patch ->
      xref =
        Enum.find_value(causes, fn cause ->
          cause.bundle_id == patch.bundle_id && cause.pr_xref
        end)

      send_message(repo_conn, [patch], {:bundle_pulled, xref, reason})
    end)
  end

  defp bundle_page_url([%Patch{bundle_id: bundle_id} | _]) when not is_nil(bundle_id),
    do: bundle_url(Endpoint, :show, bundle_id)

  defp bundle_page_url(_), do: nil

  defp send_status(
         repo_conn,
         %Batch{id: id, commit: commit},
         message
       ) do
    patches =
      id
      |> Patch.all_for_batch()
      |> Repo.all()

    send_status(repo_conn, id, patches, message)

    unless is_nil(commit) do
      {msg, status} = Batcher.Message.generate_status(message)

      case GitHub.post_commit_status(
             repo_conn,
             {commit, status, msg, batch_url(Endpoint, :show, id)}
           ) do
        :ok ->
          :ok

        err ->
          Logger.warning(
            "send_status: failed to post commit status for batch #{id}: #{inspect(err)}"
          )
      end
    end
  end

  defp send_status(repo_conn, batch_id, patches, message) do
    {msg, status} = Batcher.Message.generate_status(message)

    Enum.each(patches, fn patch ->
      case GitHub.post_commit_status(
             repo_conn,
             {patch.commit, status, msg, batch_url(Endpoint, :show, batch_id)}
           ) do
        :ok ->
          :ok

        err ->
          Logger.warning(
            "send_status: failed to post commit status for patch #{patch.id}: #{inspect(err)}"
          )
      end
    end)
  end

  # this should be called whenever the state of a Batch is changed using Batch.changeset
  @spec send_zulip(%Batch{}, batch_state) :: :ok | :error
  # :waiting | :running | :ok -> do nothing
  defp send_zulip(_, :waiting), do: :ok
  defp send_zulip(_, :running), do: :ok
  defp send_zulip(_, :ok), do: :ok
  # :error | :conflict | :canceled -> send notification
  defp send_zulip(batch, state) do
    {fail_message, pr_messages} =
      try do
        build_message(batch, state)
      rescue
        e ->
          e_message = "Failed to build message:\n#{inspect(e, pretty: true, width: 60)}"
          Logger.error(e_message)
          {"⚠️ bors batch failed!\n\nBatch #{batch.id}: #{state}\n\n#{e_message}", []}
      end

    Zulip.send_message(fail_message)

    pr_messages
    |> Enum.each(&Zulip.send_message/1)
  end

  # see also lib/web/templates/project/show.html.eex
  defp build_message(batch, state) do
    project = Repo.get(Project, batch.project_id)

    project_pr_url =
      Confex.fetch_env!(:bors, :html_github_root) <> "/" <> project.name <> "/pull/"

    statuses = Repo.all(Status.all_for_batch(batch.id))

    statuses_message =
      if Enum.empty?(statuses) do
        ""
      else
        "Status check(s):\n" <>
          (statuses
           |> Enum.map(&format_status/1)
           |> Enum.join("\n"))
      end

    patch_links_pr_xrefs =
      Repo.all(LinkPatchBatch.from_batch(batch.id))
      |> Enum.map(& &1.patch.pr_xref)
      |> Enum.sort()

    num_prs = length(patch_links_pr_xrefs)

    message = """
    ⚠️ `#{project.name}` bors batch [#{batch.id}](#{batch_url(Endpoint, :show, batch.id)}) failed with state: "**#{state}**"!

    #{statuses_message}

    The batch contained the following #{num_prs} PR(s):
    """

    patch_links_pr_xrefs_messages =
      patch_links_pr_xrefs
      |> Enum.with_index(1)
      |> Enum.map(fn {pr_xref, index} ->
        "(#{index}/#{num_prs}) of Batch #{batch.id}: [#{project.name}##{pr_xref}](#{project_pr_url}#{pr_xref})"
      end)

    {message, patch_links_pr_xrefs_messages}
  end

  def format_status(status) do
    if status.url do
      "- [#{status.identifier} (#{BorsNG.BatchView.stringify_state(status.state)})](#{status.url})"
    else
      "- #{status.identifier} (#{BorsNG.BatchView.stringify_state(status.state)})"
    end
  end

  @spec get_repo_conn(%Project{}) :: {{:installation, number}, number}
  defp get_repo_conn(project) do
    Project.installation_connection(project.repo_xref, Repo)
  end

  defp put_incomplete_on_hold(repo_conn, batch) do
    batches =
      batch.project_id
      |> Batch.all_for_project(:running)
      |> where([b], b.id != ^batch.id and b.priority < ^batch.priority)
      |> Repo.all()

    ids = Enum.map(batches, & &1.id)

    Status
    |> where([s], s.batch_id in ^ids)
    |> Repo.delete_all()

    Enum.each(batches, &send_status(repo_conn, &1, :delayed))

    Batch
    |> where([b], b.id in ^ids)
    |> Repo.update_all(set: [state: :waiting])
  end

  defp poll_after_delay(project) do
    poll_at = (project.batch_delay_sec + 1) * 1000
    Process.send_after(self(), {:poll, :once}, poll_at)
  end

  # Validate that there are no duplicate running batchers for the same project
  defp check_self(project_id) do
    if Application.get_env(:bors, :is_test) do
      :ok
    else
      self = self()
      ^self = BorsNG.Worker.Batcher.Registry.get(project_id)
    end
  end
end
