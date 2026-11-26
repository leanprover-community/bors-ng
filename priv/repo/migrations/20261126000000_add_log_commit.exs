defmodule BorsNG.Database.Repo.Migrations.AddLogCommit do
  use Ecto.Migration

  # The pull request's head when a command was given. `bors retry` replays an
  # approval only at the head it was given at. Rows logged before this column
  # are NULL, and an approval among them is not replayed.
  def change do
    alter table(:log) do
      add(:commit, :string)
    end
  end
end
