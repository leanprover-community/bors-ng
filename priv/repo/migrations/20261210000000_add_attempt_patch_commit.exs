defmodule BorsNG.Database.Repo.Migrations.AddAttemptPatchCommit do
  use Ecto.Migration

  # The pull request's head when `bors try` was asked. A try builds only that
  # head, and a waiting try whose pull request has another head when it
  # starts is not built. Rows made before this column are NULL, and such a
  # try builds the head its pull request has when it starts.
  def change do
    alter table(:attempts) do
      add(:patch_commit, :string)
    end
  end
end
