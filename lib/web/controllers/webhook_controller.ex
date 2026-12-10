defmodule BorsNG.WebhookController do
  @moduledoc """
  The webhook controller responds to HTTP requests
  that are initiated from other services (currently, just GitHub).

  For example, I can run `iex -S mix phx.server` and do this:

      iex> # Push state to "GitHub"
      iex> alias BorsNG.GitHub
      iex> alias BorsNG.GitHub.ServerMock
      iex> alias BorsNG.Database
      iex> ServerMock.put_state(%{
      ...>   {:installation, 91} => %{ repos: [
      ...>     %GitHub.Repo{
      ...>       id: 14,
      ...>       name: "test/repo",
      ...>       owner: %{
      ...>         id: 6,
      ...>         login: "bors-fanboi",
      ...>         avatar_url: "data:image/svg+xml,<svg></svg>",
      ...>         type: :user
      ...>       }}
      ...>   ] },
      ...>   {{:installation, 91}, 14} => %{
      ...>     branches: %{},
      ...>     comments: %{1 => []},
      ...>     pulls: %{
      ...>       1 => %GitHub.Pr{
      ...>         number: 1,
      ...>         title: "Test",
      ...>         body: "Mess",
      ...>         state: :open,
      ...>         base_ref: "master",
      ...>         head_sha: "00000001",
      ...>         user: %GitHub.User{
      ...>           id: 6,
      ...>           login: "bors-fanboi",
      ...>           avatar_url: "data:image/svg+xml,<svg></svg>"}}},
      ...>     statuses: %{},
      ...>     files: %{}}})
      iex> # The installation now exists; notify bors about it.
      iex> BorsNG.WebhookController.do_webhook(%{
      ...>   body_params: %{
      ...>     "installation" => %{ "id" => 91 },
      ...>     "sender" => %{
      ...>       "id" => 6,
      ...>       "login" => "bors-fanboi",
      ...>       "avatar_url" => "" },
      ...>     "action" => "created" }}, "github", "installation")
      iex> # This starts a background sync process with the installation.
      iex> # Watch it happen in the user interface.
      iex> BorsNG.Worker.SyncerInstallation.wait_hot_spin_xref(91)
      iex> proj = Database.Repo.get_by!(Database.Project, repo_xref: 14)
      iex> proj.name
      "test/repo"
      iex> patch = Database.Repo.get_by!(Database.Patch, pr_xref: 1)
      iex> patch.title
      "Test"
  """

  use BorsNG.Web, :controller

  require Logger

  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Bundles
  alias BorsNG.Worker.BranchDeleter
  alias BorsNG.Worker.DelegationInvalidator
  alias BorsNG.Worker.Labeler
  alias BorsNG.Command
  alias BorsNG.Database.Batch
  alias BorsNG.Database.Context.Logging
  alias BorsNG.Database.Context.Permission
  alias BorsNG.Database.Installation
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.GitHub
  alias BorsNG.Worker.Syncer
  alias BorsNG.Worker.SyncerInstallation

  @doc """
  This action is reached via `/webhook/:provider`

  The event is handled in a task. The request gives it up to
  `:webhook_reply_timeout_ms`, 5 seconds by default, well inside the 10 that
  GitHub waits for an answer. A handler that calls GitHub can take longer:
  the GitHub client makes one request at a time, so its calls wait for the
  others. If GitHub gave up first, the request would end, and the handler
  with it, so a command in a comment would be lost. Instead the request
  answers 202 and the handler carries on.

  An event handled in time is answered as before: 200, 404 for an event bors
  doesn't handle, or, for an exception, its status.

  A handler answered 202 logs when it finishes, and any exception. One that
  is still running when bors stops, or when its supervisor is restarted, is
  stopped without a line of its own, and GitHub shows its delivery as
  answered: its `still running` warning, with no `finished after` to match,
  is the only record.
  """
  def webhook(conn, %{"provider" => "github"}) do
    event = hd(get_req_header(conn, "x-github-event"))
    timeout = Confex.get_env(:bors, :webhook_reply_timeout_ms, 5_000)
    started = System.monotonic_time(:millisecond)
    metadata = Logger.metadata()

    task =
      Task.Supervisor.async_nolink(__MODULE__.TaskSupervisor, fn ->
        Logger.metadata(metadata)
        handle_event(conn, event, started, timeout)
      end)

    case Task.yield(task, timeout) || Task.ignore(task) do
      {:ok, status} ->
        send_resp(conn, status, "")

      {:exit, _reason} ->
        send_resp(conn, 500, "")

      nil ->
        Logger.warning(
          "WebhookController: #{describe(conn, event)} still running after #{timeout} ms; answered 202"
        )

        send_resp(conn, 202, "")
    end
  end

  # The status to answer with. An exception is logged if its status is 500 or
  # more, as Plug.Cowboy logs one, and past the deadline whatever its status,
  # since the request may have answered 202. It is logged here because a
  # handler that ends after the request has answered has no request to log it.
  # `started` is taken in the request, before the task starts, so a handler
  # answered 202 is always past the deadline here.
  defp handle_event(conn, event, started, timeout) do
    late? = fn -> System.monotonic_time(:millisecond) - started >= timeout end

    status =
      try do
        case do_webhook(conn, "github", event) do
          :unknown -> 404
          _ -> 200
        end
      rescue
        e ->
          status = Plug.Exception.status(e)

          if status >= 500 or late?.() do
            Logger.error([
              "WebhookController: #{describe(conn, event)} failed\n",
              Exception.format(:error, e, __STACKTRACE__)
            ])
          end

          status
      end

    elapsed = System.monotonic_time(:millisecond) - started

    if elapsed >= timeout do
      Logger.info("WebhookController: #{describe(conn, event)} finished after #{elapsed} ms")
    end

    status
  end

  # The event, and its delivery's ID, by which GitHub's list of deliveries
  # finds it.
  defp describe(conn, event) do
    case get_req_header(conn, "x-github-delivery") do
      [delivery | _] -> "#{event} #{delivery}"
      [] -> event
    end
  end

  def do_webhook(_conn, "github", "ping") do
    :ok
  end

  # Deprecated event, but still being sent since 2020.
  def do_webhook(_conn, "github", "integration_installation") do
    :ok
  end

  def do_webhook(conn, "github", "repository"), do: do_webhook_installation_sync(conn)
  def do_webhook(conn, "github", "member"), do: do_webhook_installation_sync(conn)
  def do_webhook(conn, "github", "membership"), do: do_webhook_installation_sync(conn)
  def do_webhook(conn, "github", "team"), do: do_webhook_installation_sync(conn)
  def do_webhook(conn, "github", "organization"), do: do_webhook_installation_sync(conn)

  def do_webhook(conn, "github", "installation") do
    payload = conn.body_params
    installation_xref = payload["installation"]["id"]

    case payload["action"] do
      "deleted" ->
        Repo.delete_all(
          from(
            i in Installation,
            where: i.installation_xref == ^installation_xref
          )
        )

      "created" ->
        SyncerInstallation.start_synchronize_installation(%Installation{
          installation_xref: installation_xref
        })

      _ ->
        nil
    end

    :ok
  end

  def do_webhook(conn, "github", "installation_repositories") do
    SyncerInstallation.start_synchronize_installation(%Installation{
      installation_xref: conn.body_params["installation"]["id"]
    })
  end

  # The events whose handlers cancel the patch's batch, and for a push or a
  # close its try.
  @cancelling_actions ["synchronize", "closed", "converted_to_draft"]

  def do_webhook(conn, "github", "pull_request") do
    repo_xref = conn.body_params["repository"]["id"]
    project = Repo.get_by!(Project, repo_xref: repo_xref)
    pr = BorsNG.GitHub.Pr.from_json!(conn.body_params["pull_request"])
    action = conn.body_params["action"]
    {patch, base_change} = sync_pr(project, pr, action)

    event = %{
      action: action,
      project: project,
      patch: patch,
      author: patch.author,
      pr: pr,
      is_draft: pr.draft
    }

    # A push, a close or a draft casts its cancels before bors sends
    # anything to GitHub: the sync has stored the event's head and state, and
    # a batch that starts meanwhile compares the head it stages with the
    # row's. What a change of base ended is told after the handler, and also
    # when the handler raises. For any other event it is told first, before
    # what the event's handling replies.
    if action in @cancelling_actions do
      try do
        do_webhook_pr(conn, event)
      after
        tell_base_changed(project, patch, base_change)
      end
    else
      tell_base_changed(project, patch, base_change)
      do_webhook_pr(conn, event)
    end
  end

  def do_webhook(conn, "github", "issue_comment") do
    is_created = conn.body_params["action"] == "created"
    is_pr = Map.has_key?(conn.body_params["issue"], "pull_request")

    if is_created and is_pr do
      project =
        Repo.get_by!(Project,
          repo_xref: conn.body_params["repository"]["id"]
        )

      commenter =
        conn.body_params["comment"]["user"]
        |> GitHub.User.from_json!()
        |> Syncer.sync_user()

      comment = conn.body_params["comment"]["body"]

      # Raw, not `== true`: a missing field stays `nil` ("unknown"), so
      # `Command.run/1` falls back to the patch instead of assuming otherwise.
      %Command{
        project: project,
        commenter: commenter,
        comment: comment,
        pr_xref: conn.body_params["issue"]["number"],
        is_draft: conn.body_params["issue"]["draft"]
      }
      |> Command.run()
    end
  end

  def do_webhook(conn, "github", "pull_request_review_comment") do
    is_created = conn.body_params["action"] == "created"

    if is_created do
      pr = GitHub.Pr.from_json!(conn.body_params["pull_request"])

      project =
        Repo.get_by!(Project,
          repo_xref: conn.body_params["repository"]["id"]
        )

      commenter =
        conn.body_params["comment"]["user"]
        |> GitHub.User.from_json!()
        |> Syncer.sync_user()

      comment = conn.body_params["comment"]["body"]

      %Command{
        project: project,
        commenter: commenter,
        comment: comment,
        pr_xref: conn.body_params["pull_request"]["number"],
        pr: pr,
        patch: sync_pr_and_tell(project, pr)
      }
      |> Command.run()
    end
  end

  def do_webhook(conn, "github", "pull_request_review") do
    is_submitted = conn.body_params["action"] == "submitted"

    if is_submitted do
      pr = GitHub.Pr.from_json!(conn.body_params["pull_request"])

      project =
        Repo.get_by!(Project,
          repo_xref: conn.body_params["repository"]["id"]
        )

      commenter =
        conn.body_params["review"]["user"]
        |> GitHub.User.from_json!()
        |> Syncer.sync_user()

      comment = conn.body_params["review"]["body"]

      %Command{
        project: project,
        commenter: commenter,
        comment: comment,
        pr_xref: conn.body_params["pull_request"]["number"],
        pr: pr,
        patch: sync_pr_and_tell(project, pr)
      }
      |> Command.run()
    end
  end

  # The check suite is automatically added by GitHub.
  # But don't start until the user writes "r+"
  def do_webhook(conn, "github", "check_suite") do
    repo_xref = conn.body_params["repository"]["id"]
    branch = conn.body_params["check_suite"]["head_branch"]
    sha = conn.body_params["check_suite"]["head_sha"]
    action = conn.body_params["action"]
    project = Repo.get_by!(Project, repo_xref: repo_xref)
    staging_branch = project.staging_branch
    trying_branch = project.trying_branch

    case {action, branch} do
      {"completed", ^staging_branch} ->
        case Repo.get_by(Batch, commit: sha, project_id: project.id) do
          nil ->
            Logger.debug([
              "Ignoring check_suite completed for unknown staging commit: ",
              sha
            ])

          batch ->
            batch
            |> Batch.changeset(%{last_polled: 0})
            |> Repo.update!()

            batcher = Batcher.Registry.get(project.id)
            Batcher.poll(batcher)
        end

      {"completed", ^trying_branch} ->
        attemptor = Attemptor.Registry.get(project.id)
        Attemptor.poll(attemptor)

      _ ->
        :ok
    end
  end

  def do_webhook(conn, "github", "check_run") do
    status = conn.body_params["check_run"]["status"]

    case status do
      "completed" ->
        repo_xref = conn.body_params["repository"]["id"]
        commit = conn.body_params["check_run"]["head_sha"]
        url = conn.body_params["check_run"]["html_url"]

        identifier =
          conn.body_params["check_run"]["name"]
          |> GitHub.map_changed_status()

        conclusion = conn.body_params["check_run"]["conclusion"]
        state = GitHub.map_state_to_status(conclusion)

        project = Repo.get_by!(Project, repo_xref: repo_xref)

        batcher = Batcher.Registry.get(project.id)
        Batcher.status(batcher, {commit, identifier, state, url})

        attemptor = Attemptor.Registry.get(project.id)
        Attemptor.status(attemptor, {commit, identifier, state, url})

      _ ->
        :ok
    end
  end

  def do_webhook(conn, "github", "status") do
    repo_xref = conn.body_params["repository"]["id"]
    commit = conn.body_params["commit"]["sha"]

    identifier =
      conn.body_params["context"]
      |> GitHub.map_changed_status()

    url = conn.body_params["target_url"]
    state = GitHub.map_state_to_status(conn.body_params["state"])
    project = Repo.get_by!(Project, repo_xref: repo_xref)
    batcher = Batcher.Registry.get(project.id)
    Batcher.status(batcher, {commit, identifier, state, url})
    attemptor = Attemptor.Registry.get(project.id)
    Attemptor.status(attemptor, {commit, identifier, state, url})
  end

  def do_webhook(_conn, "github", event) do
    Logger.info(["WebhookController: Got unknown GitHub event: ", event])
    :unknown
  end

  # Stores the pull request as the event has it, head included. A head that
  # moved is a push, whatever the event: the `synchronize` that reported it
  # may never have been handled (GitHub does not redeliver a failed delivery
  # by itself), and the batcher's check at staging compares the live head
  # with this row, so a new head stored here goes with a push's cancel. The
  # events that cancel by themselves are left to do so, and say what they
  # say. Returns the patch, and what a change of base ended, for
  # `tell_base_changed/3`: nothing is sent to GitHub here.
  defp sync_pr(project, pr, action) do
    stored = Repo.get_by(Patch, project_id: project.id, pr_xref: pr.number)

    # Read before the sync, which ends a retargeted patch's delegations and
    # drops the approval it holds for its bundle. A bundle's members keep
    # that approval on their rows while their batch waits or runs, and the
    # batch merges into the branch it was made for: the reply tells of a
    # discarded approval only if it was held outside a batch.
    retargeted = stored != nil and Syncer.retargeted?(stored, pr)

    ended_at_old_base =
      if retargeted do
        [
          delegations: Permission.patch_has_active_delegation?(stored.id),
          held_approval: Bundles.held_outside_batch?(stored)
        ]
        |> Enum.filter(&elem(&1, 1))
        |> Keyword.keys()
      else
        []
      end

    patch = Syncer.sync_patch(project.id, pr)

    if action not in @cancelling_actions and
         stored != nil and stored.commit not in [nil, patch.commit] do
      Logger.warning(
        "WebhookController: PR ##{pr.number} moved from #{inspect(stored.commit)} to " <>
          "#{inspect(patch.commit)} with no synchronize (#{inspect(action)}); handling it as a push"
      )

      pushed(project, patch)
    end

    if ended_at_old_base != [],
      do: {patch, {stored.into_branch, ended_at_old_base}},
      else: {patch, nil}
  end

  # Stores the pull request as a review has it, and says what a change of
  # base ended before the review's command runs.
  defp sync_pr_and_tell(project, pr) do
    {patch, base_change} = sync_pr(project, pr, nil)
    tell_base_changed(project, patch, base_change)
    patch
  end

  # The sync ended the delegations of a pull request whose base a person
  # changed, and dropped the approval it held for its bundle
  # (`Syncer.sync_patch/2`). Say which, and take the `delegated` label off.
  # The other paths that sync a patch end them silently.
  #
  # A push, a close or a draft has cast its cancels before this, and the
  # rest of its handling may come before it too. Any other event's handling
  # comes after it: the command of a review, or of a pull request's body
  # when it is opened. A comment that GitHub refuses is logged, and the
  # event is handled all the same.
  defp tell_base_changed(_project, _patch, nil), do: :ok

  defp tell_base_changed(project, patch, {old_base, ended}) do
    if :delegations in ended, do: Labeler.reconcile_delegated(patch)

    project.repo_xref
    |> Project.installation_connection(Repo)
    |> GitHub.post_comment(
      patch.pr_xref,
      base_changed_message(old_base, patch.into_branch, ended)
    )
    |> case do
      :ok ->
        :ok

      error ->
        Logger.warning(
          "WebhookController: failed to say on PR ##{patch.pr_xref} what its change of base " <>
            "ended: #{inspect(error)}"
        )
    end
  end

  @doc false
  def base_changed_message(old_base, new_base, ended \\ [:delegations]) do
    ":no_entry_sign: This pull request's base changed from `#{old_base}` to `#{new_base}`, " <>
      base_change_ended(ended)
  end

  defp base_change_ended([:delegations]) do
    "so I removed its delegations: a delegation is for the pull request into the base " <>
      "it had, whose `bors.toml` says which paths it covers. To delegate again, reply " <>
      "with `bors d+` (to delegate the PR author) or `bors d=list,of,github,usernames`."
  end

  defp base_change_ended([:held_approval]) do
    "so I discarded the approval it held for its linked bundle: an approval is for the " <>
      "pull request into the base it had. To approve it again, reply with `bors r+`."
  end

  defp base_change_ended([:delegations, :held_approval]) do
    "so I removed its delegations and discarded the approval it held for its linked " <>
      "bundle: both are for the pull request into the base it had, whose `bors.toml` " <>
      "says which paths a delegation covers. To delegate again, reply with `bors d+` " <>
      "(to delegate the PR author) or `bors d=list,of,github,usernames`; to approve " <>
      "it again, reply with `bors r+`."
  end

  # What a push does: cancel the patch's batch and try, and re-check its
  # delegations against the new head.
  defp pushed(project, patch) do
    batcher = Batcher.Registry.get(project.id)
    Batcher.cancel(batcher, patch.id, :push)
    attemptor = Attemptor.Registry.get(project.id)
    Attemptor.cancel(attemptor, patch.id)

    # Fire-and-forget: revoke delegations whose author commits since delegation
    # touch paths configured in bors.toml's [delegation] invalidate_on_paths.
    # Runs after patch.commit is updated so it sees the new head.
    Task.Supervisor.start_child(BorsNG.Worker.Syncer.Supervisor, fn ->
      DelegationInvalidator.invalidate_for_patch(patch.id)
    end)
  end

  def do_webhook_installation_sync(conn) do
    payload = conn.body_params
    installation_xref = payload["installation"]["id"]

    SyncerInstallation.start_synchronize_installation(%Installation{
      installation_xref: installation_xref
    })
  end

  # Only the transition cleans up; other events on an already-draft PR take
  # their normal clauses. So a `bors try` running on a draft survives an
  # unrelated label or edit event, and a push or close still cancels it.
  def do_webhook_pr(_conn, %{
        is_draft: true,
        project: project,
        patch: patch,
        action: "converted_to_draft"
      }) do
    had_incomplete_batch =
      patch.id
      |> Batch.all_for_patch(:incomplete)
      |> Repo.one()
      |> Kernel.is_nil()
      |> Kernel.not()

    {delegation_count, _} = Permission.undelegate_patch(patch.id)

    # A draft ends the approval as `bors r-` does, whether it is queued,
    # waiting to be queued, or left by a failed build for `bors retry`.
    Logging.log_approval_ended(patch, :draft)

    # Cancel unconditionally. Even with no batch, a bundled patch may hold
    # an approval while its siblings catch up. A draft cannot keep it. If
    # there is nothing to revoke, this is a no-op. The cancel is cast before
    # bors sends anything to GitHub, the label included.
    had_held_bundle_approval = patch.bundle_reviewer != nil
    batcher = Batcher.Registry.get(project.id)
    Batcher.cancel(batcher, patch.id, :draft)
    Labeler.reconcile_delegated(patch)

    if had_incomplete_batch or had_held_bundle_approval or delegation_count > 0 do
      project.repo_xref
      |> Project.installation_connection(Repo)
      |> GitHub.post_comment!(
        patch.pr_xref,
        draft_mode_message(
          had_incomplete_batch,
          had_held_bundle_approval,
          delegation_count
        )
      )
    end
  end

  def do_webhook_pr(conn, %{
        action: "opened",
        project: project,
        author: author,
        pr: pr,
        patch: patch
      }) do
    Project.ping!(project.id)

    %{
      "pull_request" => %{
        "body" => body,
        "number" => number
      }
    } = conn.body_params

    %Command{
      project: project,
      commenter: author,
      comment: body,
      pr_xref: number,
      pr: pr,
      patch: patch
    }
    |> Command.run()
  end

  def do_webhook_pr(_conn, %{action: "closed", project: project, patch: p, pr: pr}) do
    Project.ping!(project.id)
    Repo.update!(Patch.changeset(p, %{open: false}))

    # A close ends the approval as `bors r-` does, so that a reopen does not
    # bring it back for `bors retry` or for a wait to queue it. A merge that
    # GitHub reports as one (`pr.merged`) arrives here too, and logs nothing:
    # bors's own without `use_squash_merge`, which pushes a merge of the head
    # to the base, and one made on GitHub. With `use_squash_merge`, bors
    # pushes a squash of the pull request and closes it itself, and GitHub
    # reports a close that is not a merge: it is logged as any close is,
    # after the merge, and ends nothing that a merged pull request needs.
    unless pr.merged, do: Logging.log_approval_ended(p, :closed)

    # Ensure a closed PR is removed from any waiting/running batches and try jobs
    batcher = Batcher.Registry.get(project.id)
    # Batcher.cancel is the same as running bors r-
    Batcher.cancel(batcher, p.id, :closed)
    attemptor = Attemptor.Registry.get(project.id)
    Attemptor.cancel(attemptor, p.id)
    BranchDeleter.delete(p)

    # A PR abandoned without merging has no reason to keep its delegations, so
    # wipe them and take the `delegated` label off. A merge that GitHub
    # reports as one also arrives here as a "closed" event, and we
    # deliberately leave its delegations and labels in place as a historical
    # record (the rows expire and get swept in time; see LIFECYCLE_LABELS.md).
    # A squash merge by bors (`use_squash_merge`) arrives as a close that is
    # not a merge, and its delegations are wiped as an abandoned PR's are.
    unless pr.merged do
      Permission.undelegate_patch(p.id)
      Labeler.reconcile_delegated(p)
    end
  end

  def do_webhook_pr(conn, %{action: "reopened", project: project, patch: p}) do
    Project.ping!(project.id)
    commit = conn.body_params["pull_request"]["head"]["sha"]
    Repo.update!(Patch.changeset(p, %{open: true, commit: commit}))
  end

  def do_webhook_pr(conn, %{action: "synchronize", project: pro, patch: p}) do
    commit = conn.body_params["pull_request"]["head"]["sha"]
    p = Repo.update!(Patch.changeset(p, %{commit: commit}))
    pushed(pro, p)
  end

  def do_webhook_pr(conn, %{action: "edited", project: project, patch: patch}) do
    %{
      "pull_request" => %{
        "title" => title,
        "body" => body,
        "base" => %{"ref" => base_ref}
      }
    } = conn.body_params

    patch =
      Repo.update!(
        Patch.changeset(patch, %{
          title: title,
          body: body,
          into_branch: base_ref
        })
      )

    # A base-branch change on a bundled PR can leave the bundle's stack roots
    # disagreeing on a target branch, which wedges it at activation
    # (`final_target` in the batcher). The edit already landed on GitHub, so we
    # can't refuse it — warn the bundle now instead of failing silently later.
    # Only base changes matter; title/body edits leave the bundle shape alone.
    if patch.bundle_id != nil and get_in(conn.body_params, ["changes", "base"]) != nil do
      warn_if_bundle_unqueueable(project, patch)
    end
  end

  def do_webhook_pr(_conn, %{action: action}) do
    Logger.info(["WebhookController: Got unknown action: ", action])
  end

  defp warn_if_bundle_unqueueable(project, patch) do
    members = Bundles.members(patch.bundle_id)

    case Bundles.final_target(members) do
      {:error, :branch_mismatch} ->
        conn = Project.installation_connection(project.repo_xref, Repo)
        body = Batcher.Message.generate_message({:bundle_base_edit_mismatch, patch.pr_xref})
        Enum.each(members, &GitHub.post_comment!(conn, &1.pr_xref, body))

      {:ok, _} ->
        :ok
    end
  end

  defp draft_mode_message(
         had_incomplete_batch,
         had_held_bundle_approval,
         delegation_count
       ) do
    action_summary =
      []
      |> maybe_prepend_action(had_incomplete_batch, "removed this PR from the merge queue")
      |> maybe_prepend_action(
        had_held_bundle_approval,
        "discarded the approval it held for its linked bundle"
      )
      |> maybe_prepend_action(delegation_count > 0, "removed existing delegations")
      |> Enum.reverse()
      |> Enum.join(", ")

    "This pull request is now in draft mode. I #{action_summary}."
  end

  defp maybe_prepend_action(actions, true, action), do: [action | actions]
  defp maybe_prepend_action(actions, false, _action), do: actions
end
