defmodule BorsNG.Worker.Syncer do
  @moduledoc """
  A background task that pulls a full list of opened pull requests from a repo.
  Patches that don't come up get closed,
  and patches that don't exist get created.
  """

  alias BorsNG.Worker.Syncer
  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Database.Context.Permission
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.GitHub

  @type tcollaborator :: GitHub.tcollaborator()
  @type trepo_perm :: GitHub.trepo_perm()

  require Logger

  def start_synchronize_project(project) do
    {:ok, _} =
      Task.Supervisor.start_child(
        Syncer.Supervisor,
        fn -> synchronize_project(project) end
      )
  end

  def synchronize_project(%Project{id: id}) do
    synchronize_project(id)
  end

  def synchronize_project(project_id) do
    {:ok, _} = Registry.register(Syncer.Registry, project_id, {})
    conn = Project.installation_project_connection(project_id, Repo)

    synchronize_project_collaborators(conn, project_id)
    open_patches = Repo.all(Patch.all_for_project(project_id, :open))
    open_prs = GitHub.get_open_prs!(conn)
    deltas = synchronize_patches(open_patches, open_prs)
    Enum.each(deltas, &do_synchronize!(project_id, &1))

    Project.ping!(project_id)
  end

  @spec synchronize_project_collaborators_by_role(
          Project.t(),
          [tcollaborator],
          :users | :members,
          trepo_perm | nil
        ) ::
          {:ok, Project.t()} | {:error, any()}
  def synchronize_project_collaborators_by_role(project, collaborators, association, github_perm)
      # keep in sync with @atom_list_no_nil in database/project_permission.ex
      when association in [:users, :members] and
             github_perm in [:admin, :maintain, :push, :triage, :pull] do
    authorized_users =
      collaborators
      |> Enum.filter(fn %{perms: perms} -> perms[github_perm] end)
      |> Enum.map(fn %{user: user} -> user end)

    saved_users =
      authorized_users
      |> Enum.map(&Syncer.sync_user/1)

    project
    |> Repo.preload(association)
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.put_assoc(association, saved_users)
    |> Repo.update()
  end

  def synchronize_project_collaborators_by_role(project, _, _, nil) do
    {:ok, project}
  end

  def synchronize_project_collaborators(repo_conn, project_id) do
    project = Repo.get!(Project, project_id)

    with {:ok, users} <-
           GitHub.get_collaborators_by_repo(repo_conn),
         {:ok, project} <-
           synchronize_project_collaborators_by_role(
             project,
             users,
             :users,
             project.auto_reviewer_required_perm
           ),
         {:ok, project} <-
           synchronize_project_collaborators_by_role(
             project,
             users,
             :members,
             project.auto_member_required_perm
           ) do
      Logger.debug(["Syncer: refreshed project collaborators", inspect(project)])
      :ok
    else
      {:error, error} ->
        Logger.warning(["Syncer: Error pulling repo collaborators: ", inspect(error)])
        {:error, error}

      :error ->
        Logger.warning("Syncer: Error pulling repo collaborators (no description)")
    end
  end

  @doc """
  Returns a list of all patches that should be synchronized.

  Note: This will return a list of all opened pull requests,
  as well as a list of patches that should be closed.
  It does not perform any filtering on open PRs, because those
  still need to have their metadata synced.
  """
  @spec synchronize_patches([%Patch{}], [%GitHub.Pr{}]) ::
          [{:open, %GitHub.Pr{}} | {:close, %Patch{}}]
  def synchronize_patches(open_patches, open_prs) do
    open_prs_map =
      open_prs
      |> Enum.map(&{&1.number, &1})
      |> Map.new()

    closings =
      open_patches
      |> Enum.filter(fn %{pr_xref: pr_xref} ->
        not Map.has_key?(open_prs_map, pr_xref)
      end)
      |> Enum.map(&{:close, &1})

    openings = Enum.map(open_prs, &{:open, &1})
    openings ++ closings
  end

  def do_synchronize!(project_id, {:open, pr}) do
    sync_patch(project_id, pr)
  end

  def do_synchronize!(project_id, {:close, patch}) do
    batcher = Batcher.Registry.get(project_id)
    Batcher.cancel(batcher, patch.id, :closed)
    attemptor = Attemptor.Registry.get(project_id)
    Attemptor.cancel(attemptor, patch.id)

    patch
    |> Patch.changeset(%{open: false})
    |> Repo.update!()
  end

  @spec sync_patch(integer, GitHub.Pr.t()) :: Patch.t()
  def sync_patch(project_id, pr) do
    number = pr.number
    author = sync_user(pr.user)

    data = %{
      project_id: project_id,
      into_branch: pr.base_ref,
      head_ref: pr.head_ref,
      pr_xref: number,
      title: pr.title,
      body: pr.body,
      commit: pr.head_sha,
      author_id: author.id,
      open: pr.state == :open,
      author: author,
      is_draft: pr.draft
    }

    data =
      case pr.mergeable do
        nil -> data
        _ -> Map.put(data, :is_mergeable, pr.mergeable)
      end

    case Repo.get_by(Patch, project_id: project_id, pr_xref: number) do
      nil ->
        try do
          Repo.insert!(struct(Patch, data))
        rescue
          Ecto.ConstraintError ->
            # sync_patch runs in the web request process, so two concurrent
            # webhooks for the same PR (or a webhook racing the background
            # syncer) can both see `nil` here and both try to insert the same
            # (project_id, pr_xref). The unique index (patches_pr_xref_index)
            # makes the loser raise; update the now-existing row instead of
            # crashing the request — a crash just 500s the webhook and GitHub
            # redelivers it.
            patch = Repo.get_by!(Patch, project_id: project_id, pr_xref: number)
            update_patch(patch, data, pr)
        end

      patch ->
        update_patch(patch, data, pr)
    end
  end

  # A base that differs from the one on the row was chosen by a person (bors
  # records its own retargets before they sync back). A delegation is given
  # for the pull request into the base it had, whose `bors.toml` its paths
  # are read from. So the delegations end with the old base, in one
  # transaction with the new one: whoever reads the new base finds no
  # delegation to rely on. This is every path that stores a base from
  # GitHub, so it does not wait on the `edited` webhook. A row with no base
  # yet is not a retarget.
  #
  # An approval is for the pull request into the base it had, too. One that
  # the patch holds for its bundle is on this row, and goes with the old base
  # in the same write. One that waits to be queued, or that a retry would
  # repeat, is compared with the base when it is used (`Patch.base?/2`). One
  # in a batch stays: the batch merges into the branch it was made for.
  #
  # The row is read again under its lock (`Patch.for_update/1`), and the
  # write is made from that read. A delegation or a held approval is written
  # under the same lock, and only while the row has the base it was given
  # for: one written first is ended here, and one written after sees the
  # new base.
  defp update_patch(patch, data, pr) do
    {:ok, patch} =
      Repo.transaction(fn ->
        patch = Repo.one!(Patch.for_update(patch.id))
        data = forget_stale_retarget(data, patch, pr)

        if retargeted?(patch, pr) do
          Permission.undelegate_patch(patch.id)

          patch
          |> Patch.changeset(Map.merge(data, %{bundle_reviewer: nil, bundle_approver_id: nil}))
          |> Repo.update!()
        else
          Repo.update!(Patch.changeset(patch, data))
        end
      end)

    patch
  end

  @doc """
  Whether the pull request, as GitHub has it, has another base than the one
  bors recorded for the patch.
  """
  @spec retargeted?(Patch.t(), GitHub.Pr.t()) :: boolean
  def retargeted?(%Patch{into_branch: nil}, _pr), do: false
  def retargeted?(%Patch{into_branch: base}, pr), do: base != pr.base_ref

  # Bors records its own base edits in into_branch before they sync back, so
  # a different base was retargeted by a person. Honor that choice: forget the
  # bundle's base-restore bookkeeping (retargeted_from). A later unlink will
  # leave the person's base as they set it.
  defp forget_stale_retarget(data, %Patch{} = patch, pr) do
    if patch.into_branch != pr.base_ref do
      Map.put(data, :retargeted_from, nil)
    else
      data
    end
  end

  @spec sync_user(GitHub.User.t()) :: %User{}
  def sync_user(gh_user), do: sync_user(gh_user, 3)

  # Webhooks are handled concurrently, and two can sync users who share a
  # login at once, as when GitHub's Copilot reviewer reviews a PR that its
  # Copilot agent opened: one can rename a row away, or take the login,
  # between the other's lookups and its write, and the unique index refuses
  # the second. Two can also insert the same new user. The rows have changed
  # since the loser read them, so it reads them again.
  defp sync_user(gh_user, tries) do
    do_sync_user(gh_user)
  rescue
    e in Ecto.ConstraintError ->
      if tries > 1, do: sync_user(gh_user, tries - 1), else: reraise(e, __STACKTRACE__)
  end

  defp do_sync_user(gh_user) do
    case Repo.get_by(User, user_xref: gh_user.id) do
      nil ->
        case Repo.get_by(User, login: gh_user.login) do
          nil ->
            Repo.insert!(%User{
              user_xref: gh_user.id,
              login: gh_user.login
            })

          user ->
            if user.user_xref != gh_user.id do
              Logger.debug(
                "Syncer: sync_user: github user #{inspect(gh_user.login)} changed id from #{inspect(user.user_xref)} to #{inspect(gh_user.id)}"
              )

              rename_away(user)

              # And then insert a new one for the actual new user
              Repo.insert!(%User{
                user_xref: gh_user.id,
                login: gh_user.login
              })
            else
              user
            end
        end

      user ->
        if user.login != gh_user.login do
          Logger.debug(
            "Syncer: sync_user: github user id #{inspect(gh_user.id)} changed username from #{inspect(user.login)} to #{inspect(gh_user.login)}"
          )

          # Another user may hold the login: an account that has since left
          # it, or another account that GitHub shows under the same login, as
          # it does its Copilot reviewer and its Copilot agent. Rename that one
          # away first, or the unique index on logins refuses the update.
          # Logins are citext on Postgres, so a change of case finds the user
          # itself, which stays.
          case Repo.get_by(User, login: gh_user.login) do
            %User{id: id} = holder when id != user.id -> rename_away(holder)
            _ -> :ok
          end

          user
          |> User.changeset(%{login: gh_user.login})
          |> Repo.update!()
        else
          user
        end
    end
  end

  # Rename a user we had in the database to a login that's not a valid
  # GitHub login, so that another user can take theirs.
  defp rename_away(user) do
    user
    |> User.changeset(%{login: "#{user.login}/renamed/#{user.id}"})
    |> Repo.update!()
  end

  @doc """
  Wait for synchronization to finish by hot-spinning.
  Used in test cases.
  """
  def wait_hot_spin(project_id) do
    case Registry.lookup(Syncer.Registry, project_id) do
      [{_, _}] -> wait_hot_spin(project_id)
      _ -> :ok
    end
  end
end
