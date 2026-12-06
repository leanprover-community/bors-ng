defmodule BorsNG.Database.Repo.Migrations.AddLogIntoBranch do
  use Ecto.Migration

  # The pull request's base when a command was given. `bors retry` replays an
  # approval only into the base it was given for. Rows logged before this
  # column are NULL, and an approval among them is not replayed.
  def change do
    alter table(:log) do
      add(:into_branch, :string)
    end
  end
end
