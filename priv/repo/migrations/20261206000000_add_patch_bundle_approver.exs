defmodule BorsNG.Database.Repo.Migrations.AddPatchBundleApprover do
  use Ecto.Migration

  # Who gave the approval a patch holds for its bundle. `bundle_reviewer` is
  # the name the batch records, which `bors r=` sets to other names. The
  # approval enters the bundle's batch only if its giver may still approve
  # the pull request. Rows held before this column are NULL, and their giver
  # is looked up by `bundle_reviewer` as a login.
  def change do
    alter table(:patches) do
      add(:bundle_approver_id, references(:users, on_delete: :nilify_all))
    end
  end
end
