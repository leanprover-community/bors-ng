defmodule BorsNG.WorkerCasts do
  @moduledoc """
  The casts that `BorsNG.Worker.Batcher.reviewed/7` and
  `BorsNG.Worker.Attemptor.tried/5` send, for a test that hands one to a
  worker itself.

  Each is built from the patch's row as it is when the test calls it: the
  head and the base that a command would have read, and no giver, whom the
  batcher then looks up by the reviewer's name as a login. An approval's has
  no mark of the log either, so a wait it starts ends only when the log's
  last approval or withdrawal is a withdrawal.
  """

  alias BorsNG.Database.Patch
  alias BorsNG.Database.Repo

  @doc "`{:reviewed, …}` for `reviewer`'s approval of the patch as its row has it."
  def reviewed(patch_id, reviewer) do
    patch = Repo.get!(Patch, patch_id)
    {:reviewed, patch_id, reviewer, patch.commit, patch.into_branch, nil, nil}
  end

  @doc "`{:tried, …}` for a try of the patch at the head and into the base its row has."
  def tried(patch_id, arguments) do
    patch = Repo.get!(Patch, patch_id)
    {:tried, patch_id, arguments, patch.commit, patch.into_branch}
  end
end
