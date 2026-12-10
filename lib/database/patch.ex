defmodule BorsNG.Database.Patch do
  @moduledoc """
  Corresponds to a pull request in GitHub.

  A closed patch may not be r+'ed,
  nor can a patch associated with a completed batch be r+'ed again,
  though a patch may be merged and r+'ed at the same time.
  """

  use BorsNG.Database.Model

  @type t :: %__MODULE__{}
  @type id :: pos_integer

  schema "patches" do
    belongs_to(:project, Project)
    field(:into_branch, :string)
    field(:pr_xref, :integer)
    field(:title, :string)
    field(:body, :string)
    field(:commit, :string)
    field(:open, :boolean, default: true)
    field(:priority, :integer, default: 0)
    field(:is_single, :boolean, default: false)
    field(:is_mergeable, :boolean, default: true)
    field(:is_draft, :boolean, default: false)
    belongs_to(:author, User)
    belongs_to(:bundle, PatchBundle)
    field(:bundle_reviewer, :string)
    # Who gave the approval held in `bundle_reviewer`: the name the batch
    # records, which `bors r=` sets to other names.
    belongs_to(:bundle_approver, User)
    belongs_to(:stacked_on, Patch)
    field(:head_ref, :string)
    field(:retargeted_from, :string)
    timestamps()
  end

  @spec changeset(t | Ecto.Changeset.t(), map) :: Ecto.Changeset.t()
  @doc """
  Builds a changeset based on the `struct` and `params`.
  """
  def changeset(struct, params \\ %{}) do
    struct
    |> cast(params, [
      :pr_xref,
      :title,
      :body,
      :commit,
      :project_id,
      :author_id,
      :open,
      :into_branch,
      :priority,
      :is_single,
      :is_mergeable,
      :is_draft,
      :bundle_id,
      :bundle_reviewer,
      :bundle_approver_id,
      :stacked_on_id,
      :head_ref,
      :retargeted_from
    ])
    |> unique_constraint(:pr_xref, name: :patches_pr_xref_index, match: :suffix)
  end

  @doc "`base?/2`, for a guard."
  defguard is_base(patch, base)
           when is_binary(base) and
                  (patch.into_branch == base or patch.retargeted_from == base)

  @doc """
  Whether `base` is the base a person gave this pull request: the base it
  has, or the one bors moved it from when it queued the pull request's
  bundle (`retargeted_from`, which a person's later change of base forgets).

  An approval is for the pull request into the base it had when it was given:
  what a pull request changes depends on its base. So an approval given for
  `base` counts for the pull request as it is only if this holds.
  """
  @spec base?(t, binary | nil) :: boolean
  def base?(%Patch{} = patch, base), do: is_base(patch, base)

  @doc """
  The patch's row, read under a lock that lasts until the transaction around
  the read ends. What is given for the pull request into its base, and what
  a change of base ends, are written under it: a change of base
  (`Syncer.sync_patch/2`), a delegation (`bors d+`), an approval held for a
  bundle, its discard after `bors d-`, and the queueing of a bundle. Read
  it in `Repo.transaction/1`, and lock several rows in the order of their
  ids.
  """
  @spec for_update(id) :: Ecto.Queryable.t()
  def for_update(id) do
    from(p in Patch, where: p.id == ^id, lock: "FOR UPDATE")
  end

  @spec all_for_batch(Batch.id()) :: Ecto.Queryable.t()
  def all_for_batch(batch_id) do
    from(p in Patch,
      join: l in LinkPatchBatch,
      on: l.patch_id == p.id,
      where: l.batch_id == ^batch_id,
      order_by: [desc: p.pr_xref]
    )
  end

  @spec all_links_not_err() :: Ecto.Queryable.t()
  defp all_links_not_err do
    from(l in LinkPatchBatch,
      join: b in Batch,
      on: l.batch_id == b.id and b.state != ^:error and b.state != ^:canceled
    )
  end

  @spec all(:awaiting_review) :: Ecto.Queryable.t()
  def all(:awaiting_review) do
    all = all_links_not_err()

    from(p in Patch,
      left_join: l in subquery(all),
      on: l.patch_id == p.id,
      where: is_nil(l.batch_id),
      where: p.open,
      order_by: [desc: p.pr_xref]
    )
  end

  @spec all_for_project(Project.id(), :open | :awaiting_review) :: Ecto.Queryable.t()
  def all_for_project(project_id, :open) do
    from(p in Patch,
      where: p.open,
      where: p.project_id == ^project_id,
      order_by: [desc: p.pr_xref]
    )
  end

  def all_for_project(project_id, :awaiting_review) do
    from(p in Patch.all(:awaiting_review),
      where: p.project_id == ^project_id,
      order_by: [desc: p.pr_xref]
    )
  end

  @spec dups_in_batches() :: Ecto.Queryable.t()
  def dups_in_batches do
    all = all_links_not_err()

    from(p in Patch,
      left_join: l in subquery(all),
      on: l.patch_id == p.id,
      where: p.open,
      group_by: p.id,
      having: count(p.id) > 1
    )
  end

  @spec all_for_bundle(PatchBundle.id()) :: Ecto.Queryable.t()
  def all_for_bundle(bundle_id) do
    from(p in Patch,
      where: p.bundle_id == ^bundle_id,
      order_by: [asc: p.pr_xref]
    )
  end

  @spec ci_skip?(t) :: boolean()
  def ci_skip?(patch) do
    rexp = ~r/\[ci skip\]\[skip ci\]\[skip netlify\]/
    title = patch.title || ""
    body = patch.body || ""
    String.match?(title, rexp) or String.match?(body, rexp)
  end
end
