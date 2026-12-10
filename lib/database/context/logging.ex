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

  @doc """
  Records that the pull request was closed without being merged (`:closed`)
  or made a draft (`:draft`), which ends its approval as `bors r-` does: a
  later `bors retry` finds nothing to repeat (`most_recent_replayable/1`),
  and a wait to queue the approval ends at its next poll (`last_approval/1`).
  Logged by bors itself, under no user: who closed the pull request or made
  it a draft is not what ends the approval.
  """
  @spec log_approval_ended(Patch.t(), :closed | :draft) :: Log.t()
  def log_approval_ended(patch, reason) when reason in [:closed, :draft] do
    %Log{
      patch_id: patch.id,
      user_id: nil,
      cmd: {:approval_ended, reason},
      commit: patch.commit,
      into_branch: patch.into_branch
    }
    |> Repo.insert!()
  end

  @spec most_recent_cmd(Patch.t()) :: {User.t(), BorsNG.Command.cmd()} | nil
  def most_recent_cmd(patch) do
    case most_recent_replayable(patch) do
      {user, cmd, _commit, _base} -> {user, cmd}
      _ -> nil
    end
  end

  @doc """
  The command `bors retry` would replay, who gave it, and the pull request's
  head and base when they did (each nil for a command logged before bors
  recorded it).

  When the last approval or try was ended since, by `bors r-`, `bors try-`,
  or a close or a draft (`log_approval_ended/2`), `{:ended, log, ended}`
  instead: the entry that ended it, with its user, and `:approval` or `:try`
  for what it ended. Nil if the log holds no approval or try to replay.
  """
  @spec most_recent_replayable(Patch.t()) ::
          {User.t(), BorsNG.Command.cmd(), binary | nil, binary | nil}
          | {:ended, Log.t(), :approval | :try}
          | nil
  def most_recent_replayable(%Patch{id: id}) do
    from(l in Log)
    |> where([l], l.patch_id == ^id)
    |> order_by([l], desc: l.updated_at, desc: l.id)
    |> preload([l], :user)
    |> Repo.all()
    |> find_replayable_cmd()
  end

  @doc """
  The last approval (`bors r+`, `bors r=`) or withdrawal logged for the
  patch: `{:approved, commit, base, user_id}`, with the head and the base it
  was given for (each nil for one logged before bors recorded it) and the id
  of the user who gave it, who said the command (nil if the entry has
  none); `:withdrawn` for `bors r-` or for a close or a draft that ended the
  approval (`log_approval_ended/2`); or nil if there is neither.
  """
  @spec last_approval(Patch.t()) ::
          {:approved, binary | nil, binary | nil, pos_integer | nil} | :withdrawn | nil
  def last_approval(%Patch{id: id}) do
    from(l in Log)
    |> where([l], l.patch_id == ^id)
    |> order_by([l], desc: l.updated_at, desc: l.id)
    |> Repo.all()
    |> Enum.find_value(fn
      %Log{cmd: :deactivate} -> :withdrawn
      %Log{cmd: {:approval_ended, _}} -> :withdrawn
      %Log{cmd: :activate} = log -> {:approved, log.commit, log.into_branch, log.user_id}
      %Log{cmd: {:activate_by, _}} = log -> {:approved, log.commit, log.into_branch, log.user_id}
      _ -> nil
    end)
  end

  # Walk the command history from most recent to oldest.
  # - Return {:activate} / {:try, _} immediately — these are replayable.
  # - Stop on :deactivate / :try_cancel — the last intent was to stop;
  #   do not replay past a deliberate cancellation. A close that is not a
  #   merge, or a draft, stops it too (`log_approval_ended/2`). Return the
  #   entry, and what it ended, if an approval or a try came before it.
  # - Skip :retry and all other commands (ping, delegate, priority, etc.).
  defp find_replayable_cmd([]), do: nil

  defp find_replayable_cmd([%Log{cmd: cmd, user: user} = log | rest]) do
    cond do
      replayable?(cmd) -> {user, cmd, log.commit, log.into_branch}
      stop_search?(cmd) -> ended_by(log, rest)
      true -> find_replayable_cmd(rest)
    end
  end

  defp ended_by(log, earlier) do
    case Enum.find(earlier, &replayable?(&1.cmd)) do
      nil -> nil
      %Log{cmd: {:try, _}} -> {:ended, log, :try}
      %Log{} -> {:ended, log, :approval}
    end
  end

  defp replayable?(:activate), do: true
  defp replayable?({:activate_by, _}), do: true
  defp replayable?({:try, _}), do: true
  defp replayable?(_), do: false

  defp stop_search?(:deactivate), do: true
  defp stop_search?(:try_cancel), do: true
  defp stop_search?({:approval_ended, _}), do: true
  defp stop_search?(_), do: false
end
