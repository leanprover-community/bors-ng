defmodule BorsNG.Worker.Attemptor do
  require Logger

  @moduledoc """
  An "Attemptor" manages the set of running attempts (that is, "try jobs").
  It implements this set of rules:

    * When a patch is tried,
      We immediately merge it with master into the trying branch.
    * The project's CI is occasionally polled,
      if a attempt is currently running.
      After polling, the completion logic is run.
    * If a notification related to the underlying CI is received,
      the completion logic is run.
    * When the completion logic is run, the either succeeded or failed.
  """

  use GenServer

  alias BorsNG.Worker.Batcher
  alias BorsNG.Database.Attempt
  alias BorsNG.Database.AttemptStatus
  alias BorsNG.Database.Context.Logging
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.Repo
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.GitHub

  # Public API

  def start_link(project_id) do
    GenServer.start_link(__MODULE__, project_id)
  end

  @doc """
  Starts a try of the pull request at `commit` into `base`, the head and the
  base it had when `bors try` was asked (and, for a delegate, checked
  against the delegation's paths in that base's `bors.toml`). A push since
  then, or a change of base by a person, leaves the try unstarted: a try
  builds only the head it was asked for, into the base it was asked for,
  which a delegate's check saw. A base that bors moved for the patch's
  bundle ends nothing (`Patch.base?/2`).
  """
  def tried(pid, patch_id, arguments, commit, base) when is_integer(patch_id) do
    GenServer.cast(pid, {:tried, patch_id, arguments, commit, base})
  end

  def cancel(pid, patch_id) when is_integer(patch_id) do
    GenServer.cast(pid, {:cancel, patch_id})
  end

  def status(pid, stat) do
    GenServer.cast(pid, {:status, stat})
  end

  def poll(pid) do
    send(pid, :poll_once)
  end

  # Server callbacks

  def init(project_id) do
    Process.send_after(
      self(),
      :poll,
      trunc(Confex.fetch_env!(:bors, :poll_period) * :rand.uniform(2) * 0.5)
    )

    {:ok, project_id}
  end

  def handle_cast(args, project_id) do
    do_handle_cast(args, project_id)
    {:noreply, project_id}
  end

  def do_handle_cast({:tried, patch_id, arguments, commit, base}, project_id) do
    patch = Repo.get!(Patch, patch_id)
    ^project_id = patch.project_id
    project = Repo.get!(Project, project_id)

    case Repo.all(Attempt.all_for_patch(patch_id, :incomplete)) do
      [] ->
        # There is no currently running attempt
        # Start one
        cond do
          # The attempt is built from this `patch`, so the head checked here
          # is the head that is built.
          patch.commit != commit ->
            project
            |> get_repo_conn()
            |> send_message(patch, :try_head_moved)

          # The attempt is built into the base this `patch` has, so the base
          # checked here is the base it is built into.
          is_binary(base) and not Patch.base?(patch, base) ->
            project
            |> get_repo_conn()
            |> send_message(patch, {:try_base_changed, base})

          Patch.ci_skip?(patch) ->
            project
            |> get_repo_conn()
            |> send_message(patch, {:preflight, :ci_skip})

          true ->
            patch
            |> Attempt.new(arguments)
            |> Repo.insert!()
            |> maybe_start_attempt(project)
        end

      [_attempt | _] ->
        # There is already a running attempt
        project
        |> get_repo_conn()
        |> send_message(patch, :already_running_review)
    end
  end

  def do_handle_cast({:status, {commit, identifier, state, url}}, project_id) do
    project_id
    |> Attempt.get_by_commit(commit, :incomplete)
    |> Repo.all()
    |> case do
      [attempt] ->
        patch = Repo.get!(Patch, attempt.patch_id)
        ^project_id = patch.project_id
        project = Repo.get!(Project, project_id)

        attempt.id
        |> AttemptStatus.get_for_attempt(identifier)
        |> Repo.update_all(set: [state: state, url: url, identifier: identifier])

        if attempt.state == :running do
          maybe_complete_attempt(attempt, project, patch)
        end

      [] ->
        :ok
    end
  end

  def do_handle_cast({:cancel, patch_id}, project_id) do
    patch = Repo.get!(Patch, patch_id)
    ^project_id = patch.project_id

    case Repo.all(Attempt.all_for_patch(patch_id, :incomplete)) do
      [] ->
        :ok

      [attempt | _] ->
        attempt
        |> Attempt.changeset_state(%{state: :canceled})
        |> Repo.update!()
    end
  end

  def handle_info(:poll_once, project_id) do
    Repo.transaction(fn -> poll_(project_id) end)
    {:noreply, project_id}
  end

  def handle_info(:poll, project_id) do
    case Repo.transaction(fn -> poll_(project_id) end) do
      {:ok, :stop} ->
        {:stop, :normal, project_id}

      {:ok, :again} ->
        Process.send_after(self(), :poll, Confex.fetch_env!(:bors, :poll_period))
        {:noreply, project_id}
    end
  end

  # Private implementation details

  defp poll_(project_id) do
    project = Repo.get(Project, project_id)

    incomplete =
      project_id
      |> Attempt.all_for_project(:running)
      |> Repo.all()

    incomplete
    |> Enum.filter(&Attempt.next_poll_is_past(&1, project))
    |> Enum.each(&poll_attempt(&1, project))

    if Enum.empty?(incomplete) do
      :stop
    else
      :again
    end
  end

  defp maybe_start_attempt(attempt, project) do
    case Repo.all(Attempt.all_for_project(project.id, :running)) do
      [] -> start_attempt(attempt, project)
      [_attempt | _] -> :ok
    end
  end

  # A try builds the head it was asked for, or nothing. A push's cancel is a
  # cast, and one cast while the attemptor completes a try is handled after
  # the callback that starts the next waiting try: so a waiting try is
  # checked here against the head its pull request has now. One made before
  # bors recorded the head builds the head the pull request has.
  defp start_attempt(attempt, project) do
    attempt =
      attempt
      |> Repo.preload(patch: [:author])

    case attempt.patch_commit do
      nil -> build_attempt(attempt, project, attempt.patch.commit)
      head when head == attempt.patch.commit -> build_attempt(attempt, project, head)
      _moved -> head_moved(attempt, project)
    end
  end

  # Nothing is built, and the next waiting try starts: the attemptor's poll
  # stops when no try runs, so nothing else would start it. The push's
  # cancel then finds nothing to cancel.
  defp head_moved(attempt, project) do
    attempt
    |> Attempt.changeset_state(%{state: :canceled})
    |> Repo.update!()

    project
    |> get_repo_conn()
    |> send_message(attempt.patch, :try_head_moved)

    maybe_start_next_attempt(:canceled, project)
  end

  defp build_attempt(attempt, project, head) do
    stmp = "#{project.trying_branch}.tmp"
    repo_conn = get_repo_conn(project)

    base =
      GitHub.get_branch!(
        repo_conn,
        attempt.into_branch
      )

    patch = attempt.patch
    arguments = attempt.arguments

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

    merged =
      GitHub.merge_branch!(
        repo_conn,
        %{
          from: head,
          to: stmp,
          commit_message: "[ci skip][skip ci][skip netlify] -bors-staging-tmp-#{patch.pr_xref}"
        }
      )

    case merged do
      :conflict ->
        send_message(repo_conn, patch, {:conflict, :try, attempt.into_branch})

        attempt
        |> Attempt.changeset(%{state: :error})
        |> Repo.update!()

      _ ->
        toml =
          Batcher.GetBorsToml.get(
            repo_conn,
            stmp
          )

        case toml do
          {:ok, toml} ->
            commit_result =
              if toml.use_squash_merge do
                case build_try_squash_commit(repo_conn, patch, toml) do
                  {:ok, {commit_message, committer}} ->
                    case GitHub.create_commit(
                           repo_conn,
                           %{
                             tree: merged.tree,
                             parents: [base.commit],
                             commit_message: commit_message,
                             committer: committer
                           }
                         ) do
                      {:ok, commit} ->
                        GitHub.force_push!(repo_conn, commit, project.trying_branch)
                        {:ok, commit}

                      {:error, :create_commit, status, _body, request_id} = error ->
                        Logger.warning(
                          "start_attempt: create_commit failed with status #{status}, request_id=#{inspect(request_id)}"
                        )

                        error

                      {:error, :create_commit} = error ->
                        Logger.warning("start_attempt: create_commit failed")
                        error
                    end

                  {:error, reason} = error ->
                    Logger.warning(
                      "start_attempt: unable to build squash commit metadata: #{inspect(reason)}"
                    )

                    error
                end
              else
                commit_message = build_try_commit_message(project, patch, arguments, toml)

                {:ok,
                 GitHub.synthesize_commit!(
                   repo_conn,
                   %{
                     branch: project.trying_branch,
                     tree: merged.tree,
                     parents: [base.commit, head],
                     commit_message: commit_message,
                     committer: toml.committer
                   }
                 )}
              end

            case commit_result do
              {:ok, commit} ->
                state = setup_statuses(attempt, toml)
                now = DateTime.to_unix(DateTime.utc_now(), :second)

                attempt
                |> Attempt.changeset(%{
                  state: state,
                  commit: commit,
                  last_polled: now
                })
                |> Repo.update!()

              {:error, _, _, _, _} ->
                attempt
                |> Attempt.changeset(%{state: :error})
                |> Repo.update!()

              {:error, :create_commit} ->
                attempt
                |> Attempt.changeset(%{state: :error})
                |> Repo.update!()

              {:error, _reason} ->
                attempt
                |> Attempt.changeset(%{state: :error})
                |> Repo.update!()
            end

          {:error, message} ->
            setup_statuses_error(
              repo_conn,
              attempt,
              patch,
              message
            )

            :error
        end
    end

    GitHub.delete_branch!(repo_conn, stmp)
  end

  # Write the attempt's CI status rows and arm its timeout.
  #
  # A previous attempt on this row may have left rows behind: this runs before
  # the caller commits the attempt to `:running`, so an attemptor that dies in
  # between (a dyno restart, say) leaves the rows without the state. Unlike
  # `statuses`, `attempt_statuses` has no unique index on
  # `(identifier, attempt_id)`, so re-inserting them does not raise — it
  # silently duplicates every row, which then double-counts in
  # `summary_database_statuses/1` and shows up twice in the try report. Clear
  # the attempt's rows before rewriting them, in one transaction, mirroring
  # `Batcher.setup_statuses/2`.
  defp setup_statuses(attempt, toml) do
    now = DateTime.to_unix(DateTime.utc_now(), :second)

    {:ok, _} =
      Repo.transaction(fn ->
        attempt.id
        |> AttemptStatus.all_for_attempt()
        |> Repo.delete_all()

        toml.status
        |> Enum.map(
          &%AttemptStatus{
            attempt_id: attempt.id,
            identifier: &1,
            url: nil,
            state: :running
          }
        )
        |> Enum.each(&Repo.insert!/1)

        attempt
        |> Attempt.changeset(%{timeout_at: now + toml.timeout_sec})
        |> Repo.update!()
      end)

    :running
  end

  defp setup_statuses_error(repo_conn, attempt, patch, message) do
    message = Batcher.Message.generate_bors_toml_error(message)

    attempt
    |> Attempt.changeset(%{state: :error})
    |> Repo.update!()

    send_message(repo_conn, patch, {:config, message})
  end

  defp poll_attempt(attempt, project) do
    patch = Repo.get!(Patch, attempt.patch_id)
    now = DateTime.to_unix(DateTime.utc_now(), :second)

    if attempt.timeout_at < now do
      timeout_attempt(attempt, project, patch)
    else
      project
      |> get_repo_conn()
      |> GitHub.get_commit_status!(attempt.commit)
      |> Enum.each(fn {identifier, state} ->
        attempt.id
        |> AttemptStatus.get_for_attempt(identifier)
        |> Repo.update_all(set: [state: state, identifier: identifier])
      end)

      maybe_complete_attempt(attempt, project, patch)
    end
  end

  defp maybe_complete_attempt(attempt, project, patch) do
    statuses = Repo.all(AttemptStatus.all_for_attempt(attempt.id))
    state = Batcher.State.summary_database_statuses(statuses)
    maybe_complete_attempt(state, project, patch, statuses)
    now = DateTime.to_unix(DateTime.utc_now(), :second)

    attempt
    |> Attempt.changeset(%{state: state, last_polled: now})
    |> Repo.update!()

    maybe_start_next_attempt(state, project)
  end

  defp maybe_complete_attempt(:ok, project, patch, statuses) do
    repo_conn = get_repo_conn(project)
    send_message(repo_conn, patch, {:succeeded, statuses})
  end

  defp maybe_complete_attempt(:error, project, patch, statuses) do
    repo_conn = get_repo_conn(project)

    erred =
      Enum.filter(
        statuses,
        &(&1.state == :error)
      )

    send_message(repo_conn, patch, {:try_failed, erred})
  end

  defp maybe_complete_attempt(:running, _project, _patch, _statuses) do
    :ok
  end

  defp maybe_start_next_attempt(:running, _project) do
    :ok
  end

  defp maybe_start_next_attempt(_state, project) do
    case Repo.all(Attempt.all_for_project(project.id, :waiting)) do
      [] ->
        :ok

      [attempt | _] ->
        maybe_start_attempt(attempt, project)
    end
  end

  defp timeout_attempt(attempt, project, patch) do
    project
    |> get_repo_conn()
    |> send_message(patch, {:timeout, :try})

    attempt
    |> Attempt.changeset(%{state: :error})
    |> Repo.update!()
  end

  defp send_message(repo_conn, patch, message) do
    body = Batcher.Message.generate_message(message)

    case GitHub.post_comment(repo_conn, patch.pr_xref, "## try\n\n#{body}") do
      :ok ->
        :ok

      err ->
        Logger.warning(
          "send_message: failed to post try comment for patch #{patch.id}: #{inspect(err)}"
        )
    end
  end

  @spec get_repo_conn(%Project{}) :: {{:installation, number}, number}
  defp get_repo_conn(project) do
    Project.installation_connection(project.repo_xref, Repo)
  end

  defp build_try_commit_message(project, patch, arguments, toml) do
    reviewer = fetch_try_reviewer(patch)
    link = %LinkPatchBatch{patch: patch, reviewer: reviewer}
    co_authors = Batcher.gather_co_authors(%{project: project}, [link])
    template = "Try ${PR_REFS}#{try_arguments_suffix(arguments)}"

    Batcher.Message.generate_commit_message(
      [link],
      toml.cut_body_after,
      co_authors,
      template
    )
  end

  defp build_try_squash_commit(repo_conn, patch, toml) do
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

      {:ok, {commit_message, %{name: user_name, email: user_email}}}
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

  defp try_arguments_suffix(arguments) do
    case arguments do
      "" -> ":"
      nil -> ":"
      _ -> ":#{arguments}"
    end
  end

  defp fetch_try_reviewer(patch) do
    case Logging.most_recent_cmd(patch) do
      {user, {:try, _}} -> user.login
      {user, :try} -> user.login
      _ -> "try"
    end
  end
end
