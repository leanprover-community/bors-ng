defmodule BorsNG.Database.Context.Logging do
  @moduledoc """
  Keeps user-accessible records of what happens to their repository.
  """

  use BorsNG.Database.Context

  # Records the pull request's head and base with the command: `bors retry`
  # replays an approval only at the head, and into the base, it was given for.
  @spec log_cmd(Patch.t(), User.t(), BorsNG.Command.cmd()) :: :ok
  def log_cmd(patch, user, cmd) do
    %Log{
      patch: patch,
      user: user,
      cmd: cmd,
      commit: patch.commit,
      into_branch: patch.into_branch
    }
    |> Repo.insert!()
  end

  @spec most_recent_cmd(Patch.t()) :: {User.t(), BorsNG.Command.cmd()} | nil
  def most_recent_cmd(patch) do
    case most_recent_replayable(patch) do
      {user, cmd, _commit, _base} -> {user, cmd}
      nil -> nil
    end
  end

  @doc """
  The command `bors retry` would replay, who gave it, and the pull request's
  head and base when they did (each nil for a command logged before bors
  recorded it).
  """
  @spec most_recent_replayable(Patch.t()) ::
          {User.t(), BorsNG.Command.cmd(), binary | nil, binary | nil} | nil
  def most_recent_replayable(%Patch{id: id}) do
    from(l in Log)
    |> where([l], l.patch_id == ^id)
    |> order_by([l], desc: l.updated_at, desc: l.id)
    |> preload([l], :user)
    |> Repo.all()
    |> find_replayable_cmd()
  end

  @doc """
  The last approval (`bors r+`, `bors r=`) or withdrawal (`bors r-`) logged
  for the patch: `{:approved, commit, base}`, with the head and the base it
  was given for (each nil for one logged before bors recorded it),
  `:withdrawn`, or nil if there is neither.
  """
  @spec last_approval(Patch.t()) ::
          {:approved, binary | nil, binary | nil} | :withdrawn | nil
  def last_approval(%Patch{id: id}) do
    from(l in Log)
    |> where([l], l.patch_id == ^id)
    |> order_by([l], desc: l.updated_at, desc: l.id)
    |> Repo.all()
    |> Enum.find_value(fn
      %Log{cmd: :deactivate} -> :withdrawn
      %Log{cmd: :activate} = log -> {:approved, log.commit, log.into_branch}
      %Log{cmd: {:activate_by, _}} = log -> {:approved, log.commit, log.into_branch}
      _ -> nil
    end)
  end

  # Walk the command history from most recent to oldest.
  # - Return {:activate} / {:try, _} immediately — these are replayable.
  # - Return nil on :deactivate / :try_cancel — the last intent was to stop;
  #   do not replay past a deliberate cancellation.
  # - Skip :retry and all other commands (ping, delegate, priority, etc.).
  defp find_replayable_cmd([]), do: nil

  defp find_replayable_cmd([%Log{cmd: cmd, user: user} = log | rest]) do
    cond do
      replayable?(cmd) -> {user, cmd, log.commit, log.into_branch}
      stop_search?(cmd) -> nil
      true -> find_replayable_cmd(rest)
    end
  end

  defp replayable?(:activate), do: true
  defp replayable?({:activate_by, _}), do: true
  defp replayable?({:try, _}), do: true
  defp replayable?(_), do: false

  defp stop_search?(:deactivate), do: true
  defp stop_search?(:try_cancel), do: true
  defp stop_search?(_), do: false
end
