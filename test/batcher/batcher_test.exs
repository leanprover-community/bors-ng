defmodule BorsNG.Worker.BatcherTest do
  use BorsNG.Worker.TestCase

  alias BorsNG.Worker.Batcher
  alias BorsNG.Database.Batch
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.Status
  alias BorsNG.GitHub
  alias BorsNG.GitHub.FullUser
  alias BorsNG.GitHub.Pr
  alias BorsNG.GitHub.User, as: GitHubUser

  import Ecto.Query

  setup do
    inst =
      %Installation{installation_xref: 91}
      |> Repo.insert!()

    proj =
      %Project{
        name: "project_name",
        installation_id: inst.id,
        repo_xref: 14,
        staging_branch: "staging"
      }
      |> Repo.insert!()

    {:ok, inst: inst, proj: proj}
  end

  defp labels_for(pr) do
    GitHub.ServerMock.get_state()
    |> get_in([{{:installation, 91}, 14}, :labels, pr]) || []
  end

  test "cancel all", %{proj: proj} do
    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: 0,
        into_branch: "master"
      }
      |> Repo.insert!()

    link =
      %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id}
      |> Repo.insert!()

    link2 =
      %LinkPatchBatch{patch_id: patch2.id, batch_id: batch.id}
      |> Repo.insert!()

    Batcher.handle_cast({:cancel_all}, proj.id)
    assert nil == Repo.get(LinkPatchBatch, link.id)
    assert nil == Repo.get(LinkPatchBatch, link2.id)
  end

  test "partially cancel a waiting batch", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: 0,
        into_branch: "master"
      }
      |> Repo.insert!()

    link =
      %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id}
      |> Repo.insert!()

    link2 =
      %LinkPatchBatch{patch_id: patch2.id, batch_id: batch.id}
      |> Repo.insert!()

    Batcher.handle_cast({:cancel, patch.id}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   "Bors build canceled.\n\nAddress comments or fix if necessary, and then someone with permission can run `bors r+`."
                 ],
                 2 => []
               },
               statuses: %{"N" => %{"bors" => :error}},
               files: %{}
             }
           }

    assert nil == Repo.get(LinkPatchBatch, link.id)
    refute nil == Repo.get(LinkPatchBatch, link2.id)
  end

  test "cancel a running batch with one patch", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: 1,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id} |> Repo.insert!()
    Batcher.handle_cast({:cancel, patch.id}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   "Bors build canceled.\n\nAddress comments or fix if necessary, and then someone with permission can run `bors r+`."
                 ]
               },
               statuses: %{"N" => %{"bors" => :error}},
               files: %{}
             }
           }

    assert :canceled == Repo.get(Batch, batch.id).state
  end

  test "cancel a running batch with two patches", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "P",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: 1,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{
      patch_id: patch.id,
      batch_id: batch.id,
      reviewer: "nobody"
    }
    |> Repo.insert!()

    %LinkPatchBatch{
      patch_id: patch2.id,
      batch_id: batch.id,
      reviewer: "nobody"
    }
    |> Repo.insert!()

    Batcher.handle_cast({:cancel, patch.id, :push}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   "Bors build canceled because the PR branch was pushed to.\n\nThis cancels the in-progress bors run; if the push also touched a delegation-restricted path, any affected delegation is revoked in a separate comment. Address comments or fix if necessary, and then someone with permission can re-run `bors r+` once the PR is ready."
                 ],
                 2 => [
                   "This PR was included in a batch that was canceled, it will be automatically retried"
                 ]
               },
               statuses: %{
                 "N" => %{"bors" => :error},
                 "P" => %{"bors" => :error}
               },
               files: %{}
             }
           }

    assert :canceled == Repo.get(Batch, batch.id).state
    link2 = Repo.one!(from(l in LinkPatchBatch, where: l.batch_id != ^batch.id))
    assert link2.patch_id == patch2.id
  end

  test "ignore cancel on not-running patch", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:cancel, patch.id}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{1 => []},
               statuses: %{},
               files: %{}
             }
           }
  end

  test "rejects running patches", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: 0,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id} |> Repo.insert!()
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => ["Already running a review"]
               },
               statuses: %{},
               files: %{}
             }
           }
  end

  test "rejects a patch with a blocked label", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        labels: %{1 => ["no"]},
        statuses: %{"Z" => %{}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\nblock_labels = [ "no" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [":-1: Rejected by label"]
               },
               labels: %{1 => ["no"]},
               statuses: %{"Z" => %{}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\nblock_labels = [ "no" ]/}}
             }
           }
  end

  describe "dependencies" do
    @dependency_toml ~s/status = [ "ci" ]\n[dependencies]\nkeywords = ["depends on:"]/

    # PR 2, at commit "Z" with the [dependencies] toml, with `labels` and the
    # description `body`.
    defp put_dependency_state(body, labels \\ ["blocked"], extra \\ %{}) do
      GitHub.ServerMock.put_state(
        Map.merge(
          %{
            {{:installation, 91}, 14} => %{
              branches: %{},
              commits: %{},
              comments: %{2 => []},
              labels: %{2 => labels},
              statuses: %{"Z" => %{}},
              files: %{"Z" => %{"bors.toml" => @dependency_toml}},
              pulls: %{
                2 => %Pr{
                  number: 2,
                  title: "T",
                  body: body,
                  state: :open,
                  base_ref: "master",
                  head_sha: "Z",
                  head_ref: "b",
                  base_repo_id: 14,
                  head_repo_id: 14
                }
              }
            }
          },
          extra
        )
      )
    end

    defp insert_dependent_patch(proj, params \\ %{}) do
      %Patch{project_id: proj.id, pr_xref: 2, commit: "Z", into_branch: "master"}
      |> Map.merge(params)
      |> Repo.insert!()
    end

    defp insert_dependency(proj, open) do
      %Patch{project_id: proj.id, pr_xref: 1, commit: "Y", into_branch: "master", open: open}
      |> Repo.insert!()
    end

    defp comments_on_2 do
      GitHub.ServerMock.get_state()[{{:installation, 91}, 14}].comments[2]
    end

    test "a closed dependency does not block, even with the label", %{proj: proj} do
      # dependent-issues has not taken the label off since #1 merged.
      put_dependency_state("- [x] depends on: #1")
      insert_dependency(proj, false)
      patch = insert_dependent_patch(proj)

      Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

      assert [_batch] = Repo.all(Batch)
      assert labels_for(2) == ["blocked"]
    end

    test "an open dependency blocks without the label", %{proj: proj} do
      # dependent-issues has not run since the dependency was added.
      put_dependency_state("- [ ] depends on: #1", [])
      insert_dependency(proj, true)
      patch = insert_dependent_patch(proj)

      Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

      assert [comment] = comments_on_2()
      assert comment =~ "Rejected: this pull request depends on #1."
      assert [] == Repo.all(Batch)
    end

    test "the label alone does not block", %{proj: proj} do
      # Every dependency line was deleted since dependent-issues last ran.
      put_dependency_state("Adds a lemma.")
      patch = insert_dependent_patch(proj)

      Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

      assert [_batch] = Repo.all(Batch)
    end

    test "waits when the description cannot be read", %{proj: proj} do
      put_dependency_state("- [ ] depends on: #1", ["blocked"], %{get_pr_error: 1})
      patch = insert_dependent_patch(proj)

      Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

      assert comments_on_2() == [
               ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
             ]

      assert [] == Repo.all(Batch)
    end

    test "a closed dependency in another repository does not block", %{proj: proj} do
      put_dependency_state("- [ ] depends on: leanprover/lean4#5", [], %{
        issue_states: %{{"leanprover/lean4", 5} => :closed}
      })

      patch = insert_dependent_patch(proj)

      Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

      assert [_batch] = Repo.all(Batch)
    end

    test "waits when GitHub cannot say whether a dependency is closed", %{proj: proj} do
      put_dependency_state("- [ ] depends on: leanprover/lean4#5", [], %{
        issue_states: %{{"leanprover/lean4", 5} => :error}
      })

      patch = insert_dependent_patch(proj)

      Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

      assert comments_on_2() == [
               ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
             ]

      assert [] == Repo.all(Batch)
    end

    # PR 2 (at "Z", listing `body` as GitHub has it now) and PR 3 (at "X"),
    # ready to build with the [dependencies] toml.
    defp put_start_state(body, extra \\ %{}) do
      pr = fn xref, sha, body ->
        %Pr{
          number: xref,
          title: "T",
          body: body,
          state: :open,
          base_ref: "master",
          head_sha: sha,
          head_ref: "b#{xref}",
          base_repo_id: 14,
          head_repo_id: 14
        }
      end

      GitHub.ServerMock.put_state(
        Map.merge(
          %{
            {{:installation, 91}, 14} => %{
              branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
              commits: %{},
              comments: %{2 => [], 3 => []},
              statuses: %{},
              files: %{"staging.tmp" => %{"bors.toml" => @dependency_toml}},
              pulls: %{2 => pr.(2, "Z", body), 3 => pr.(3, "X", "Adds a lemma.")},
              pr_commits: %{2 => [], 3 => []}
            }
          },
          extra
        )
      )
    end

    defp queue(proj, patches) do
      batch =
        %Batch{project_id: proj.id, state: :waiting, into_branch: "master", last_polled: 0}
        |> Repo.insert!()

      Enum.each(patches, fn patch ->
        %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id, reviewer: "rvr"}
        |> Repo.insert!()
      end)

      batch
    end

    defp start(proj, batch) do
      Batch |> Repo.get!(batch.id) |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
      Batcher.handle_info({:poll, :once}, proj.id)
      Repo.get!(Batch, batch.id)
    end

    defp patch_ids(batch) do
      batch.id |> Patch.all_for_batch() |> Repo.all() |> Enum.map(& &1.id)
    end

    test "a patch whose description gained an open dependency leaves before building",
         %{proj: proj} do
      put_start_state("- [ ] depends on: #1")
      insert_dependency(proj, true)
      # bors's copy of the description predates the edit.
      patch = insert_dependent_patch(proj, %{body: "Adds a lemma."})

      other =
        Repo.insert!(%Patch{project_id: proj.id, pr_xref: 3, commit: "X", into_branch: "master"})

      batch = queue(proj, [patch, other])

      # #3 waits to be merged again without #2, then builds.
      batch = start(proj, batch)
      assert batch.state == :waiting
      assert patch_ids(batch) == [other.id]
      assert [comment] = comments_on_2()
      assert comment =~ "left the queue without building because it depends on #1."

      assert start(proj, batch).state == :running
      assert patch_ids(batch) == [other.id]
    end

    test "a dependency reopened since r+ cancels a batch of one", %{proj: proj} do
      put_start_state("- [ ] depends on: #1")
      insert_dependency(proj, true)
      batch = queue(proj, [insert_dependent_patch(proj)])

      assert start(proj, batch).state == :canceled
      assert [comment] = comments_on_2()
      assert comment =~ "left the queue without building because it depends on #1."
    end

    test "a closed dependency lets the patch build", %{proj: proj} do
      put_start_state("- [ ] depends on: #1")
      insert_dependency(proj, false)
      patch = insert_dependent_patch(proj)
      batch = queue(proj, [patch])

      assert start(proj, batch).state == :running
      assert patch_ids(batch) == [patch.id]
      assert [] == comments_on_2()
    end

    test "a patch whose dependencies GitHub cannot check leaves before building",
         %{proj: proj} do
      put_start_state("- [ ] depends on: leanprover/lean4#5", %{
        issue_states: %{{"leanprover/lean4", 5} => :error}
      })

      batch = queue(proj, [insert_dependent_patch(proj)])

      assert start(proj, batch).state == :canceled
      assert [comment] = comments_on_2()
      assert comment =~ "bors could not check the dependencies in its description on GitHub."
    end
  end

  test "rejects a patch with a bad PR status", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :error}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [":-1: Rejected by PR status"]
               },
               statuses: %{"Z" => %{"cn" => :error}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }
  end

  test "Approve a patch which does not require reviewers", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            ".github/CODEOWNERS" => ~s"""
            secrets.json               @my_org/my_team
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{1 => []},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "00000001",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               statuses: %{"Z" => %{"bors" => :running, "cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   use_codeowners = true
                   """
                 },
                 "master" => %{
                   ".github/CODEOWNERS" => ~s"""
                   secrets.json               @my_org/my_team
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}}
             }
           }
  end

  test "rejects a patch with missing require reviewers", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            ".github/CODEOWNERS" => ~s"""
            bors.toml               @my_org/my_team
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               teams: %{
                 "my_org" => %{
                   "my_team" => %{}
                 }
               },
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "00000001",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               comments: %{
                 1 => [":-1: Rejected because of missing code owner approval"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   use_codeowners = true
                   """
                 },
                 "master" => %{
                   ".github/CODEOWNERS" => ~s"""
                   bors.toml               @my_org/my_team
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "rejects patch when get_pr_files fails during CODEOWNERS check", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            ".github/CODEOWNERS" => ~s"""
            bors.toml               @my_org/my_team
            """
          }
        }
      },
      get_pr_files_error: 1
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    assert repo.comments[1] == [":-1: Rejected because of missing code owner approval"]
    assert repo.statuses["Z"]["cn"] == :ok

    # When preflight checks reject a patch, no batch should be created.
    assert [] == Repo.all(Batch)
  end

  test "rejects patch when CODEOWNERS parsing raises during CODEOWNERS check", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            ".github/CODEOWNERS" => 123
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    assert repo.comments[1] == [":-1: Rejected because of missing code owner approval"]
    assert repo.statuses["Z"]["cn"] == :ok

    # When preflight checks reject a patch, no batch should be created.
    assert [] == Repo.all(Batch)
  end

  test "rejects a patch with missing require reviewers - path docs/CODEOWNERS", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            "docs/CODEOWNERS" => ~s"""
            bors.toml               @my_org/my_team
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               teams: %{
                 "my_org" => %{
                   "my_team" => %{}
                 }
               },
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "00000001",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               comments: %{
                 1 => [":-1: Rejected because of missing code owner approval"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   use_codeowners = true
                   """
                 },
                 "master" => %{
                   "docs/CODEOWNERS" => ~s"""
                   bors.toml               @my_org/my_team
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "rejects a patch with missing require reviewers - path CODEOWNERS", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            "CODEOWNERS" => ~s"""
            bors.toml               @my_org/my_team
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               teams: %{
                 "my_org" => %{
                   "my_team" => %{}
                 }
               },
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "00000001",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               comments: %{
                 1 => [":-1: Rejected because of missing code owner approval"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   use_codeowners = true
                   """
                 },
                 "master" => %{
                   "CODEOWNERS" => ~s"""
                   bors.toml               @my_org/my_team
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "rejects a patch with missing require reviewers - using prefix in CODEOWNERS", %{
    proj: proj
  } do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """,
            "lib/go-mercury/init.go" => ~s"""
                      func init() {}
            """
          },
          "master" => %{
            ".github/CODEOWNERS" => ~s"""
            /lib/go-mercury/               @my_org/my_team
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               teams: %{
                 "my_org" => %{
                   "my_team" => %{}
                 }
               },
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "00000001",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               comments: %{
                 1 => [":-1: Rejected because of missing code owner approval"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   use_codeowners = true
                   """,
                   "lib/go-mercury/init.go" => ~s"""
                             func init() {}
                   """
                 },
                 "master" => %{
                   ".github/CODEOWNERS" => ~s"""
                   /lib/go-mercury/               @my_org/my_team
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "rejects a patch with missing require reviewers - using wildcard in CODEOWNERS", %{
    proj: proj
  } do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        teams: %{
          "my_org" => %{
            "my_team" => %{}
          }
        },
        statuses: %{"Z" => %{"cn" => :ok}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "00000001",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            use_codeowners = true
            """
          },
          "master" => %{
            ".github/CODEOWNERS" => ~s"""
            *.toml               @my_org/my_team
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvrr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               teams: %{
                 "my_org" => %{
                   "my_team" => %{}
                 }
               },
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "00000001",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               comments: %{
                 1 => [":-1: Rejected because of missing code owner approval"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   use_codeowners = true
                   """
                 },
                 "master" => %{
                   ".github/CODEOWNERS" => ~s"""
                   *.toml               @my_org/my_team
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0, "approvers" => []}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "a still-waiting prerun poll re-arms silently", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :running}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    # The first arm announces the wait once.
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    waiting_comment =
      ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."

    assert %{comments: %{1 => [^waiting_comment]}} =
             GitHub.ServerMock.get_state()[{{:installation, 91}, 14}]

    # Later iterations that are still waiting must not comment again: at one
    # poll per minute, a comment per iteration is spam.
    Batcher.handle_info({:prerun_poll, 1, {"rvr", patch}}, proj.id)
    Batcher.handle_info({:prerun_poll, 2, {"rvr", patch}}, proj.id)

    assert %{comments: %{1 => [^waiting_comment]}} =
             GitHub.ServerMock.get_state()[{{:installation, 91}, 14}]
  end

  test "Poll on a pending (waiting) PR status. Then reject after that CI fails.", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :running}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :running}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }

    path = [{{:installation, 91}, 14}, :statuses, "Z"]

    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        path,
        &Map.put(&1, "cn", :error)
      )
    )

    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":-1: Rejected by PR status",
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :error}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }
  end

  test "times out immediately when prerun timeout is zero", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :running}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            prerun_timeout_sec = 0
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state[{{:installation, 91}, 14}].comments[1] == [
             "GitHub status checks took too long to complete, so bors is giving up. You can adjust bors configuration to have it wait longer if you like."
           ]

    assert [] == Repo.all(Batch)
  end

  test "waits when get_labels fails during preflight", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      },
      get_labels_error: 1
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state[{{:installation, 91}, 14}].comments[1] == [
             ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
           ]

    assert [] == Repo.all(Batch)
  end

  test "waits when get_reviews fails during preflight", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            required_approvals = 1
            """
          }
        },
        reviews: %{1 => %{"APPROVED" => 1, "CHANGES_REQUESTED" => 0}}
      },
      get_reviews_error: 1
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state[{{:installation, 91}, 14}].comments[1] == [
             ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
           ]

    assert [] == Repo.all(Batch)
  end

  test "waits when get_commit_reviews fails during preflight", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            required_approvals = 1
            up_to_date_approvals = true
            """
          }
        },
        reviews: %{1 => %{"APPROVED" => 1, "CHANGES_REQUESTED" => 0}}
      },
      get_reviews_error: 1
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state[{{:installation, 91}, 14}].comments[1] == [
             ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
           ]

    assert [] == Repo.all(Batch)
  end

  test "Poll on a pending (waiting) PR status. Then accept after that CI succeeds.", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :running}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :running}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }

    path = [{{:installation, 91}, 14}, :statuses, "Z"]

    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        path,
        &Map.put(&1, "cn", :ok)
      )
    )

    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :ok, "bors" => :running}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }
  end

  test "Poll on an unset PR status. Then reject after that CI fails.", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok, "arbitrary_uninterested_status" => :running}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn", "cm" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :ok, "arbitrary_uninterested_status" => :running}},
               files: %{
                 "Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn", "cm" ]/}
               }
             }
           }

    path = [{{:installation, 91}, 14}, :statuses, "Z"]

    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        path,
        &Map.put(&1, "cm", :error)
      )
    )

    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":-1: Rejected by PR status",
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{
                 "Z" => %{
                   "cn" => :ok,
                   "cm" => :error,
                   "arbitrary_uninterested_status" => :running
                 }
               },
               files: %{
                 "Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn", "cm" ]/}
               }
             }
           }
  end

  test "Poll on an unset PR status. Then accept after that CI succeeds.", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn", "cm" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn", "cm" ]/}
               }
             }
           }

    path = [{{:installation, 91}, 14}, :statuses, "Z"]

    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        path,
        &Map.put(&1, "cm", :ok)
      )
    )

    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :ok, "cm" => :ok, "bors" => :running}},
               files: %{
                 "Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn", "cm" ]/}
               }
             }
           }
  end

  test "Multiple polls on a same pending (waiting) PR status. Then accept after that CI succeeds.",
       %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :running}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :running}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }

    path = [{{:installation, 91}, 14}, :statuses, "Z"]

    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        path,
        &Map.put(&1, "cn", :ok)
      )
    )

    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    Batcher.handle_info({:prerun_poll, 1000, {"rvr", patch}}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   "Stopped waiting for PR status (GitHub check) without running due to duplicate requests to run. You may check Bors to see that this PR is included in a batch by one of the other requests.",
                   "Stopped waiting for PR status (GitHub check) without running due to duplicate requests to run. You may check Bors to see that this PR is included in a batch by one of the other requests.",
                   ":clock1: Waiting for PR status (GitHub check) to be set, probably by CI. Bors will automatically try to run when all required PR statuses are set."
                 ]
               },
               statuses: %{"Z" => %{"cn" => :ok, "bors" => :running}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
             }
           }
  end

  test "rejects a patch with a requested changes", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 1}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\nrequired_approvals = 0/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [":-1: Rejected by code reviews"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\nrequired_approvals = 0/}},
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 1}}
             }
           }
  end

  test "rejects an patch with a request for changes even if it also has approvals", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 2, "CHANGES_REQUESTED" => 1}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\nrequired_approvals = 1/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [":-1: Rejected by code reviews"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\nrequired_approvals = 1/}},
               reviews: %{1 => %{"APPROVED" => 2, "CHANGES_REQUESTED" => 1}}
             }
           }
  end

  test "accepts a patch with a requested changes turned off", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 1}},
        files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{1 => []},
               statuses: %{"Z" => %{"bors" => :running, "cn" => :ok}},
               files: %{"Z" => %{"bors.toml" => ~s/status = [ "ci" ]\npr_status = [ "cn" ]/}},
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 1}}
             }
           }
  end

  test "rejects a patch with too few approved reviews", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            required_approvals = 1
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [":-1: Rejected by too few approved reviews"]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   required_approvals = 1
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "rejects a patch with too few up-to-date approved reviews", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 2, "CHANGES_REQUESTED" => 0}},
        up_to_date_reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            required_approvals = 1
            up_to_date_approvals = true
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => [
                   ":-1: Rejected by too few up-to-date approved reviews (some of the PR reviews are stale)"
                 ]
               },
               statuses: %{"Z" => %{"cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   required_approvals = 1
                   up_to_date_approvals = true
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 2, "CHANGES_REQUESTED" => 0}},
               up_to_date_reviews: %{1 => %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}}
             }
           }

    # When preflight checks reject a patch, no batch should be created!
    assert [] == Repo.all(Batch)
  end

  test "accepts a patch with approvals", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 1, "CHANGES_REQUESTED" => 0}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            required_approvals = 1
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => []
               },
               statuses: %{"Z" => %{"bors" => :running, "cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   required_approvals = 1
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 1, "CHANGES_REQUESTED" => 0}}
             }
           }
  end

  test "accepts a patch with up-to-date approvals", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"Z" => %{"cn" => :ok}},
        reviews: %{1 => %{"APPROVED" => 2, "CHANGES_REQUESTED" => 0}},
        up_to_date_reviews: %{1 => %{"APPROVED" => 1, "CHANGES_REQUESTED" => 0}},
        files: %{
          "Z" => %{
            "bors.toml" => ~s"""
            status = [ "ci" ]
            pr_status = [ "cn" ]
            required_approvals = 1
            up_to_date_approvals = true
            """
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "Z",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => []
               },
               statuses: %{"Z" => %{"bors" => :running, "cn" => :ok}},
               files: %{
                 "Z" => %{
                   "bors.toml" => ~s"""
                   status = [ "ci" ]
                   pr_status = [ "cn" ]
                   required_approvals = 1
                   up_to_date_approvals = true
                   """
                 }
               },
               reviews: %{1 => %{"APPROVED" => 2, "CHANGES_REQUESTED" => 0}},
               up_to_date_reviews: %{1 => %{"APPROVED" => 1, "CHANGES_REQUESTED" => 0}}
             }
           }
  end

  test "missing bors.toml", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => []},
               statuses: %{"N" => %{"bors" => :running}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               files: %{}
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at the same time doesn't change that.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => ""},
               commits: %{
                 "ini" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["ini"]
                 }
               },
               comments: %{1 => ["Configuration problem:\nbors.toml: not found"]},
               statuses: %{"N" => %{"bors" => :error}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               files: %{}
             }
           }
  end

  test "queue labels: r+ adds ready-to-merge, running adds bors-staging, merge leaves them",
       %{proj: proj} do
    labels_toml = ~s"""
    status = [ "ci" ]
    [labels]
    on_queue = "ready-to-merge"
    building = "bors-staging"
    failed = "awaiting-requeue"
    """

    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        # bors.toml on staging.tmp drives the batcher's CI config; on master it
        # drives the label reconcile (read from the PR's into_branch).
        files: %{
          "staging.tmp" => %{"bors.toml" => labels_toml},
          "master" => %{"bors.toml" => labels_toml}
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]
        }
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    # r+ : the PR is now queued (waiting), so it's "ready-to-merge" but not yet
    # building.
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    assert "ready-to-merge" in labels_for(1)
    refute "bors-staging" in labels_for(1)

    # Kick the waiting batch into running.
    Repo.get_by!(Batch, project_id: proj.id)
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :running
    assert "ready-to-merge" in labels_for(1)
    assert "bors-staging" in labels_for(1)

    # CI passes on the staging merge commit; the batch merges and the queue
    # labels come off.
    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        [{{:installation, 91}, 14}, :statuses, "iniN"],
        &Map.put(&1 || %{}, "ci", :ok)
      )
    )

    Repo.get_by!(Batch, project_id: proj.id)
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :ok
    # A successful merge deliberately leaves the labels in place: the PR is now
    # closed and they stand as a historical record of how it merged.
    assert "ready-to-merge" in labels_for(1)
    assert "bors-staging" in labels_for(1)
  end

  test "queue labels: a terminal build failure flags awaiting-requeue", %{proj: proj} do
    labels_toml = ~s"""
    status = [ "ci" ]
    [labels]
    on_queue = "ready-to-merge"
    building = "bors-staging"
    failed = "awaiting-requeue"
    """

    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{
          "staging.tmp" => %{"bors.toml" => labels_toml},
          "master" => %{"bors.toml" => labels_toml}
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]
        }
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    Repo.get_by!(Batch, project_id: proj.id)
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :running

    # CI fails on the staging merge commit: the single-patch batch fails
    # terminally, so the PR is flagged for a maintainer to re-queue.
    GitHub.ServerMock.put_state(
      update_in(
        GitHub.ServerMock.get_state(),
        [{{:installation, 91}, 14}, :statuses, "iniN"],
        &Map.put(&1 || %{}, "ci", :error)
      )
    )

    Repo.get_by!(Batch, project_id: proj.id)
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :error

    assert "awaiting-requeue" in labels_for(1)
    refute "ready-to-merge" in labels_for(1)
    refute "bors-staging" in labels_for(1)
  end

  test "queue labels: a batch timeout flags awaiting-requeue and clears queue labels",
       %{proj: proj} do
    labels_toml = ~s"""
    status = [ "ci" ]
    [labels]
    on_queue = "ready-to-merge"
    building = "bors-staging"
    failed = "awaiting-requeue"
    """

    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{
          "staging.tmp" => %{"bors.toml" => labels_toml},
          "master" => %{"bors.toml" => labels_toml}
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]
        }
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    Repo.get_by!(Batch, project_id: proj.id)
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :running
    assert "ready-to-merge" in labels_for(1)
    assert "bors-staging" in labels_for(1)

    # The running batch's deadline passes before CI reports: poll_batches sees
    # timeout_is_past and routes to timeout_batch, the path that previously
    # reconciled no labels at all.
    Repo.get_by!(Batch, project_id: proj.id)
    |> Batch.changeset(%{timeout_at: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :error

    assert "awaiting-requeue" in labels_for(1)
    refute "ready-to-merge" in labels_for(1)
    refute "bors-staging" in labels_for(1)
  end

  defp draft_test_pr(number, sha) do
    %Pr{
      number: number,
      title: "Test",
      body: "Mess",
      state: :open,
      base_ref: "master",
      head_sha: sha,
      head_ref: "update#{number}",
      base_repo_id: 14,
      head_repo_id: 14,
      merged: false
    }
  end

  # A draft is not supposed to reach a batch, but the command gate and the
  # convert-to-draft cleanup both hang on a webhook bors may never receive.
  # Nothing between the batch starting and the push re-checks, so this is the
  # last line of defence against merging a draft.
  test "a batch whose PR went draft after queueing does not merge", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]}
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)
    assert Repo.get_by!(Batch, project_id: proj.id).state == :running

    # The PR goes draft while the batch builds, and bors never sees the event.
    # CI then comes back green.
    key = {{:installation, 91}, 14}
    repo = GitHub.ServerMock.get_state() |> Map.get(key)

    repo = put_in(repo, [:pulls, 1, Access.key!(:draft)], true)
    GitHub.ServerMock.put_state(%{key => repo})

    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert Repo.get_by!(Batch, project_id: proj.id).state == :canceled
    assert state.branches["master"] == "ini"

    assert Enum.any?(
             state.comments[1],
             &String.contains?(&1, "left the queue without merging because it is a draft")
           )
  end

  test "a draft is ejected from its batch and the rest is re-queued", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => draft_test_pr(1, "N"),
          2 => draft_test_pr(2, "O")
        },
        pr_commits: %{1 => [], 2 => []}
      }
    })

    p1 =
      Repo.insert!(%Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"})

    p2 =
      Repo.insert!(%Patch{project_id: proj.id, pr_xref: 2, commit: "O", into_branch: "master"})

    Batcher.handle_cast({:reviewed, p1.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, p2.id, "rvr"}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    assert batch.state == :running

    # #1 goes draft mid-build; bors never sees the event.
    key = {{:installation, 91}, 14}
    repo = GitHub.ServerMock.get_state() |> Map.get(key)
    repo = put_in(repo, [:pulls, 1, Access.key!(:draft)], true)
    GitHub.ServerMock.put_state(%{key => repo})

    Batcher.do_handle_cast({:status, {batch.commit, "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert state.branches["master"] == "ini"
    assert Repo.get!(Batch, batch.id).state == :canceled

    # The draft is dropped; #2 is not punished for it and rides a fresh batch.
    requeued = Repo.one!(from(b in Batch, where: b.id != ^batch.id))
    assert requeued.state == :waiting

    assert [p2.id] ==
             requeued.id |> Patch.all_for_batch() |> Repo.all() |> Enum.map(& &1.id)

    assert Enum.any?(
             state.comments[1],
             &String.contains?(&1, "left the queue without merging because it is a draft")
           )

    assert Enum.any?(state.comments[2], &String.contains?(&1, "automatically retried"))
    refute Enum.any?(state.comments[2], &String.contains?(&1, "is a draft"))
  end

  test "a batch merges normally when no PR is a draft", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]}
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    key = {{:installation, 91}, 14}

    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert Repo.get_by!(Batch, project_id: proj.id).state == :ok
    assert state.branches["master"] == "iniN"
  end

  # Regression. `GitHub.get_pr/2` reports a failed read as
  # `{:error, :get_pr, status, pr_xref}` (the real server) or
  # `{:error, :github_call_timeout, :get_pr}` (a wedged GitHub GenServer).
  # `ServerMock` returns a bare `{:error, :get_pr}`, so a `draft_at_merge?/2`
  # that matched only the 2-tuple passed this whole file — every batcher test
  # with no `pulls` entry exercises that branch — and raised `CaseClauseError`
  # in production, inside the poll that is about to push. A batcher that dies
  # there takes the project's queue with it: `Batcher.Registry`'s crash
  # handler deletes every waiting batch. `get_pr_error` injects the real shape.
  test "a failed live read falls back to the synced draft column", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{1 => draft_test_pr(1, "N")},
        pr_commits: %{1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]}
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    # The PR goes draft *while the batch builds*, so the batch-start check is
    # already behind us. `Syncer.sync_patch/2` writes the column, but the
    # cleanup that should cancel the batch never runs — and the merge-time
    # live read cannot reach GitHub either. The mock's PR still says
    # `draft: false`, so only the column can supply the answer here.
    patch |> Patch.changeset(%{is_draft: true}) |> Repo.update!()

    key = {{:installation, 91}, 14}
    repo = GitHub.ServerMock.get_state() |> Map.get(key)
    GitHub.ServerMock.put_state(%{key => repo, get_pr_error: 1})

    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert Repo.get_by!(Batch, project_id: proj.id).state == :canceled
    assert state.branches["master"] == "ini"

    assert Enum.any?(
             state.comments[1],
             &String.contains?(&1, "left the queue without merging because it is a draft")
           )
  end

  # The other half of the fallback: a read bors cannot make must not become a
  # refusal to merge. An API blip is not evidence of a draft.
  test "a failed live read does not hold up a merge the column says is ready", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{1 => draft_test_pr(1, "N")},
        pr_commits: %{1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]}
      }
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    key = {{:installation, 91}, 14}
    repo = GitHub.ServerMock.get_state() |> Map.get(key)
    GitHub.ServerMock.put_state(%{key => repo, get_pr_error: 1})

    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert Repo.get_by!(Batch, project_id: proj.id).state == :ok
    assert state.branches["master"] == "iniN"
    refute Enum.any?(state.comments[1], &String.contains?(&1, "because it is a draft"))
  end

  # The cheap half of the guard. A PR already drafted when the batch starts is
  # ejected off the synced column, before it costs a CI run. The merge-time
  # check stays for the PR that goes draft *during* the build, which never
  # passes through here again.
  test "a draft is ejected before the batch builds", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{1 => draft_test_pr(1, "N"), 2 => draft_test_pr(2, "O")},
        pr_commits: %{1 => [], 2 => []}
      }
    })

    p1 =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        is_draft: true
      })

    p2 =
      Repo.insert!(%Patch{project_id: proj.id, pr_xref: 2, commit: "O", into_branch: "master"})

    Batcher.handle_cast({:reviewed, p1.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, p2.id, "rvr"}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    assert batch.state == :running

    # The draft never entered the build at all.
    assert [p2.id] == batch.id |> Patch.all_for_batch() |> Repo.all() |> Enum.map(& &1.id)

    state = GitHub.ServerMock.get_state() |> Map.get({{:installation, 91}, 14})
    assert hd(state.comments[1]) =~ "left the queue without building because it is a draft"
    assert [] == state.comments[2]

    # ...and #2, which did nothing wrong, merges on this pass rather than
    # being re-queued behind a wasted build.
    Batcher.do_handle_cast({:status, {batch.commit, "ci", :ok, nil}}, proj.id)

    assert Repo.get!(Batch, batch.id).state == :ok

    refute GitHub.ServerMock.get_state()
           |> get_in([{{:installation, 91}, 14}, :branches, "master"]) == "ini"
  end

  test "a batch of nothing but drafts is canceled before building", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{1 => draft_test_pr(1, "N")},
        pr_commits: %{1 => []}
      }
    })

    patch =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        is_draft: true
      })

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    assert Repo.get!(Batch, batch.id).state == :canceled

    state = GitHub.ServerMock.get_state() |> Map.get({{:installation, 91}, 14})
    assert state.branches["master"] == "ini"
    assert hd(state.comments[1]) =~ "without building because it is a draft"
  end

  # A bundle with a draft member cannot queue in the first place
  # (`Bundles.unapproved/1`), so the only way one reaches a batch is by going
  # draft after queueing with the cleanup lost. It still takes its bundle.
  test "a draft ejected before the batch builds takes its bundle with it", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => [], 3 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => draft_test_pr(1, "N"),
          2 => draft_test_pr(2, "O"),
          3 => draft_test_pr(3, "P")
        },
        pr_commits: %{1 => [], 2 => [], 3 => []}
      }
    })

    bundle = Repo.insert!(BorsNG.Database.PatchBundle.new(proj.id))

    p1 =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        bundle_id: bundle.id
      })

    p2 =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master",
        bundle_id: bundle.id
      })

    p3 =
      Repo.insert!(%Patch{project_id: proj.id, pr_xref: 3, commit: "P", into_branch: "master"})

    Enum.each([p1, p2, p3], &Batcher.handle_cast({:reviewed, &1.id, "rvr"}, proj.id))

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))

    # #1 goes draft after the bundle queued; bors never saw the event.
    Repo.get!(Patch, p1.id) |> Patch.changeset(%{is_draft: true}) |> Repo.update!()

    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    assert batch.state == :running
    assert [p3.id] == batch.id |> Patch.all_for_batch() |> Repo.all() |> Enum.map(& &1.id)

    state = GitHub.ServerMock.get_state() |> Map.get({{:installation, 91}, 14})
    assert hd(state.comments[1]) =~ "left the queue without building because it is a draft"
    assert hd(state.comments[2]) =~ "linked with #1, which was converted to draft"
    assert [] == state.comments[3]

    # A dropped bundle needs a fresh r+ on every member.
    assert Repo.get!(Patch, p1.id).bundle_reviewer == nil
    assert Repo.get!(Patch, p2.id).bundle_reviewer == nil
  end

  test "a draft in a bundle takes its sibling with it, sparing the rest", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => [], 3 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => draft_test_pr(1, "N"),
          2 => draft_test_pr(2, "O"),
          3 => draft_test_pr(3, "P")
        },
        pr_commits: %{1 => [], 2 => [], 3 => []}
      }
    })

    bundle = Repo.insert!(BorsNG.Database.PatchBundle.new(proj.id))

    p1 =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        bundle_id: bundle.id
      })

    p2 =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master",
        bundle_id: bundle.id
      })

    p3 =
      Repo.insert!(%Patch{project_id: proj.id, pr_xref: 3, commit: "P", into_branch: "master"})

    Enum.each([p1, p2, p3], &Batcher.handle_cast({:reviewed, &1.id, "rvr"}, proj.id))

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    assert batch.state == :running

    key = {{:installation, 91}, 14}
    repo = GitHub.ServerMock.get_state() |> Map.get(key)
    GitHub.ServerMock.put_state(%{key => put_in(repo, [:pulls, 1, Access.key!(:draft)], true)})

    Batcher.do_handle_cast({:status, {batch.commit, "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert state.branches["master"] == "ini"
    assert Repo.get!(Batch, batch.id).state == :canceled

    # The bundle is indivisible, so #2 goes with the draft. Only #3 re-queues.
    requeued = Repo.one!(from(b in Batch, where: b.id != ^batch.id))

    assert [p3.id] ==
             requeued.id |> Patch.all_for_batch() |> Repo.all() |> Enum.map(& &1.id)

    assert hd(state.comments[1]) =~ "left the queue without merging because it is a draft"
    assert hd(state.comments[2]) =~ "linked with #1, which was converted to draft"
    assert hd(state.comments[3]) =~ "automatically retried"

    # A dropped bundle needs a fresh r+ on every member.
    assert Repo.get!(Patch, p1.id).bundle_reviewer == nil
    assert Repo.get!(Patch, p2.id).bundle_reviewer == nil
  end

  # A bundle can lose two members to drafts at once, which needs both
  # convert-to-draft deliveries to have gone missing — if bors sees either
  # one, it cancels the batch and the bundle leaves there instead. The
  # surviving sibling still hears once: a second comment saying the same
  # thing about a different member tells it nothing it can act on.
  test "two drafts in one bundle tell their sibling once", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => [], 3 => [], 4 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => draft_test_pr(1, "N"),
          2 => draft_test_pr(2, "O"),
          3 => draft_test_pr(3, "P"),
          4 => draft_test_pr(4, "Q")
        },
        pr_commits: %{1 => [], 2 => [], 3 => [], 4 => []}
      }
    })

    bundle = Repo.insert!(BorsNG.Database.PatchBundle.new(proj.id))

    [p1, p2, p3] =
      for {xref, sha} <- [{1, "N"}, {2, "O"}, {3, "P"}] do
        Repo.insert!(%Patch{
          project_id: proj.id,
          pr_xref: xref,
          commit: sha,
          into_branch: "master",
          bundle_id: bundle.id
        })
      end

    p4 =
      Repo.insert!(%Patch{project_id: proj.id, pr_xref: 4, commit: "Q", into_branch: "master"})

    Enum.each([p1, p2, p3, p4], &Batcher.handle_cast({:reviewed, &1.id, "rvr"}, proj.id))

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    batch |> Batch.changeset(%{last_polled: 0}) |> Repo.update!()
    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.one!(from(b in Batch, where: b.project_id == ^proj.id))
    assert batch.state == :running

    # #1 and #2 both go draft during the build; bors sees neither event.
    key = {{:installation, 91}, 14}
    repo = GitHub.ServerMock.get_state() |> Map.get(key)
    repo = put_in(repo, [:pulls, 1, Access.key!(:draft)], true)
    repo = put_in(repo, [:pulls, 2, Access.key!(:draft)], true)
    GitHub.ServerMock.put_state(%{key => repo})

    Batcher.do_handle_cast({:status, {batch.commit, "ci", :ok, nil}}, proj.id)

    state = GitHub.ServerMock.get_state() |> Map.get(key)

    assert state.branches["master"] == "ini"

    # Exactly one bundle-pulled comment on #3, naming the lowest-numbered
    # draft, rather than one comment per draft.
    pulled =
      Enum.filter(state.comments[3], &String.contains?(&1, "linked with"))

    assert [comment] = pulled
    assert comment =~ "linked with #1, which was converted to draft"

    # Both drafts hear why, and the unrelated #4 is re-queued untouched.
    assert hd(state.comments[1]) =~ "without merging because it is a draft"
    assert hd(state.comments[2]) =~ "without merging because it is a draft"
    assert hd(state.comments[4]) =~ "automatically retried"
  end

  test "full runthrough (with zero patches)", %{proj: proj} do
    # Create a zero-patch batch in a "waiting" state
    # This isn't normally possible through the user interface,
    # but if the patch is canceled, but the report comment fails
    # this situation can emerged
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{},
        statuses: %{"ini" => %{}},
        files: %{
          "staging.tmp" => %{
            "bors.toml" => ~s"""
              status = [ "ci" ]
              [unstable]
              allow-empty-batches = true
            """
          }
        }
      }
    })

    %Batch{
      project_id: proj.id,
      commit: "ini",
      state: :waiting,
      last_polled: DateTime.to_unix(DateTime.utc_now(), :second),
      priority: 1,
      into_branch: "master"
    }
    |> Repo.insert!()

    # Polling at the same time doesn't change that.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # causes the zero-patch batch to cancel.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :canceled
  end

  test "full runthrough (with polling fallback)", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => []},
               statuses: %{"iniN" => %{}, "N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at the same time doesn't change that.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => []},
               statuses: %{"iniN" => %{}, "N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # Polling again should change nothing.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running
    # Force-polling again should still change nothing.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => []},
               statuses: %{"iniN" => %{}, "N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # Mark the CI as having finished.
    # At this point, just running should still do nothing.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "staging" => "iniN"
        },
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{
            commit_message:
              "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                "\nCo-authored-by: a <e>\n",
            parents: ["ini", "N"]
          }
        },
        comments: %{1 => []},
        statuses: %{
          "iniN" => %{"ci" => :ok},
          "N" => %{"bors" => :running}
        },
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      }
    })

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => []},
               statuses: %{
                 "iniN" => %{"ci" => :ok},
                 "N" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # Finally, an actual poll should finish it.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniN",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => ["Build succeeded:\n  * ci"]},
               statuses: %{
                 "iniN" => %{"bors" => :ok, "ci" => :ok},
                 "N" => %{"bors" => :ok}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }
  end

  test "batch completes successfully when GitHub status and comment posting fails", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]
        }
      },
      post_commit_status_error: 100,
      post_comment_error: 100
    })

    patch =
      %Patch{project_id: proj.id, pr_xref: 1, commit: "N", into_branch: "master"}
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    # Mark CI as passed; carry error keys through so status posting keeps failing.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "iniN"},
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{
            commit_message: "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n\nCo-authored-by: a <e>\n",
            parents: ["ini", "N"]
          }
        },
        comments: %{1 => []},
        statuses: %{"iniN" => %{"ci" => :ok}, "N" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [%GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}]
        }
      },
      post_commit_status_error: 100,
      post_comment_error: 100
    })

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)

    # Batch should be marked :ok — the merge happened even though all
    # GitHub status and comment posts failed.
    assert batch.state == :ok

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    # The merge to master actually happened.
    assert repo.branches["master"] == "iniN"

    # No "bors" status was written — all post_commit_status calls failed.
    refute Map.has_key?(repo.statuses["N"] || %{}, "bors")
    refute Map.has_key?(repo.statuses["iniN"] || %{}, "bors")

    # No comment was posted — all post_comment calls failed.
    assert repo.comments[1] == []
  end

  test "full runthrough (with wildcard)", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => []},
               statuses: %{"iniN" => %{}, "N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at the same time doesn't change that.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => []},
               statuses: %{"iniN" => %{}, "N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # Polling again should change nothing.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running
    # Force-polling again should still change nothing.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => []},
               statuses: %{"iniN" => %{}, "N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # Mark the CI as having finished.
    # At this point, just running should still do nothing.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "staging" => "iniN"
        },
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{
            commit_message:
              "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                "\nCo-authored-by: a <e>\n",
            parents: ["ini", "N"]
          }
        },
        comments: %{1 => []},
        statuses: %{
          "iniN" => %{"ci" => :ok},
          "N" => %{"bors" => :running}
        },
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      }
    })

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => []},
               statuses: %{
                 "iniN" => %{"ci" => :ok},
                 "N" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # Finally, an actual poll should finish it.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniN",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => ["Build succeeded:\n  * ci"]},
               statuses: %{
                 "iniN" => %{"bors" => :ok, "ci" => :ok},
                 "N" => %{"bors" => :ok}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }
  end

  test "refuses to merge a head that moved past patch.commit (race guard)", %{proj: proj} do
    # Integrity backstop for the delegation merge-time gate: the patch was
    # approved/gated against commit "N", but the live PR head has since advanced
    # to "O" (e.g. a `synchronize` bors never processed). Staging must refuse to
    # merge the unverified head rather than merge it. See batcher.ex's race
    # guard and DELEGATION_INVALIDATION.md, "Missed-push window".
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    # Force a poll so the batch leaves :waiting and attempts to stage.
    batch = Repo.get_by!(Batch, project_id: proj.id)

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    # The race guard fires: the batch errors out via the :race path (not some
    # other failure) instead of merging.
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :error

    state = GitHub.ServerMock.get_state()[{{:installation, 91}, 14}]

    assert "Synchronization error: the pull request's head commit changed after it was approved (most likely a new push), so the built batch no longer matches the current code and bors did not merge it. Re-run `bors r+` once the PR is ready." in state.comments[
             1
           ]

    # master never advanced and the PR was never merged — the moved head "O"
    # (which nothing verified) did not reach the target branch.
    assert state.branches["master"] == "ini"
    refute state.pulls[1].merged
    assert state.statuses["O"] == nil
  end

  test "merge conflict with master", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false,
            mergeable: false
          }
        },
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      },
      :merge_conflict => 0
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at the same time doesn't change that.
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => ""},
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]}
               },
               comments: %{
                 1 => [
                   "Merge conflict.\n\nMerge or rebase `master` into this PR and resolve the conflict, then someone with permission can run `bors r+`."
                 ]
               },
               statuses: %{"N" => %{"bors" => :error}, "iniN" => %{}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false,
                   mergeable: false
                 }
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             },
             :merge_conflict => 0
           }
  end

  test "push to master branch is a non-fast-forward update", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ]
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        # Force any push to master to fail
        push_errors: %{
          "master" => %{
            error_code: 422,
            response:
              "{\"message\":\"Update is not a fast forward\",\"documentation_url\":\"https://developer.github.com/v3/git/refs/#update-a-reference\"}"
          }
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    # Force initiate a poll to start the batch running
    batch = Repo.get_by!(Batch, project_id: proj.id)

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    # Confirm the batch is running
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    # and then make the build succeed!
    Batcher.do_handle_cast({:status, {"iniNO", "ci", :ok, nil}}, proj.id)

    batches =
      Repo.all(
        from(b in Batch,
          where: b.project_id == ^proj.id,
          order_by: [asc: b.id],
          preload: [:patches]
        )
      )

    assert Enum.count(batches) == 2
    [original, retried] = batches

    assert original.state == :error

    # a non-bisected batch is queued to run next
    assert retried.state == :waiting
    assert Enum.count(retried.patches) == 2
  end

  test "push to master branch, other 422 errors result in a crash", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        # Force any push to master to fail
        push_errors: %{
          "master" => %{error_code: 422, response: "{\"message\":\"Some other error\"}"}
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    # Force initiate a poll to start the batch running
    batch = Repo.get_by!(Batch, project_id: proj.id)

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    # Confirm the batch is running
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    # and then trigger the push
    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)

    # Verify our batch is marked as an error, and no other batches started
    batches =
      Repo.all(
        from(b in Batch,
          where: b.project_id == ^proj.id,
          order_by: [asc: b.id],
          preload: [:patches]
        )
      )

    assert Enum.count(batches) == 1
    [original] = batches

    assert original.state == :error
  end

  test "push to master branch, other error codes result in a crash", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        # Force any push to master to fail
        push_errors: %{
          "master" => %{error_code: 500, response: "{\"message\":\"Some other error\"}"}
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    # Force initiate a poll to start the batch running
    batch = Repo.get_by!(Batch, project_id: proj.id)

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    # Confirm the batch is running
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    # and then trigger the push
    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)

    # Verify our batch is marked as an error, and no other batches started
    batches =
      Repo.all(
        from(b in Batch,
          where: b.project_id == ^proj.id,
          order_by: [asc: b.id],
          preload: [:patches]
        )
      )

    assert Enum.count(batches) == 1
    [original] = batches

    assert original.state == :error
  end

  test "full runthrough and continue", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    # Submit first patch
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Submit the second one.
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Push the second one's timer, so it'll start now.
    {batch, batch2} =
      case Repo.all(Batch) do
        [batch1, batch2] ->
          if batch1.id == batch.id do
            {batch1, batch2}
          else
            {batch2, batch1}
          end
      end

    batch2
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    # Finish the first one.
    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniN",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["iniN"]
                 },
                 "iniNO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["iniN", "O"]
                 }
               },
               comments: %{1 => ["Build succeeded:\n  * ci"], 2 => []},
               statuses: %{
                 "iniN" => %{"bors" => :ok},
                 "N" => %{"bors" => :ok},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }
  end

  test "full runthrough with priority putting one on hold", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    # Submit first patch
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Submit the second one, with a higher priority.
    Batcher.handle_cast({:set_priority, patch2.id, 101}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)
    # Push the second one's timer, so it'll start now.
    {batch, batch2} =
      case Repo.all(Batch) do
        [batch1, batch2] ->
          if batch1.id == batch.id do
            {batch1, batch2}
          else
            {batch2, batch1}
          end
      end

    batch2
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    # The second one should now be the one running,
    # with the first one pushed back to the backlog.
    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["ini", "O"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{
                 "iniN" => %{"bors" => :running},
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Finally, finish the higher-priority, second batch.
    Batcher.do_handle_cast({:status, {"iniO", "ci", :ok, nil}}, proj.id)
    batch2 = Repo.get!(Batch, batch2.id)
    assert batch2.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniO",
                 "staging" => "iniO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["ini", "O"]
                 }
               },
               comments: %{2 => ["Build succeeded:\n  * ci"], 1 => []},
               statuses: %{
                 "iniN" => %{"bors" => :running},
                 "iniO" => %{"bors" => :ok},
                 "O" => %{"bors" => :ok},
                 "N" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Poll again, so that the first, lower-priority batch is started again.
    batch2
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniO",
                 "staging" => "iniON"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["iniO"]
                 },
                 "iniON" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["iniO", "N"]
                 }
               },
               comments: %{2 => ["Build succeeded:\n  * ci"], 1 => []},
               statuses: %{
                 "iniN" => %{"bors" => :running},
                 "iniO" => %{"bors" => :ok},
                 "O" => %{"bors" => :ok},
                 "N" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Finish the first one, since the higher-priority item is past it now
    Batcher.do_handle_cast({:status, {"iniON", "ci", :ok, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniON",
                 "staging" => "iniON"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["iniO"]
                 },
                 "iniON" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["iniO", "N"]
                 }
               },
               comments: %{
                 2 => ["Build succeeded:\n  * ci"],
                 1 => ["Build succeeded:\n  * ci"]
               },
               statuses: %{
                 "iniN" => %{"bors" => :running},
                 "iniON" => %{"bors" => :ok},
                 "iniO" => %{"bors" => :ok},
                 "O" => %{"bors" => :ok},
                 "N" => %{"bors" => :ok}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }
  end

  test "partial runthrough with medium priority moving one to the head of the line", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => [], 3 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          3 => %Pr{
            number: 3,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "P",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ],
          3 => [
            %GitHub.Commit{sha: "90ab", author_name: "c", author_email: "g"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch3 =
      %Patch{
        project_id: proj.id,
        pr_xref: 3,
        commit: "P",
        into_branch: "master"
      }
      |> Repo.insert!()

    # Submit first patch
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => [], 3 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 3 => %Pr{
                   number: 3,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "P",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ],
                 3 => [
                   %GitHub.Commit{sha: "90ab", author_name: "c", author_email: "g"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => [], 2 => [], 3 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 3 => %Pr{
                   number: 3,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "P",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ],
                 3 => [
                   %GitHub.Commit{sha: "90ab", author_name: "c", author_email: "g"}
                 ]
               }
             }
           }

    # Submit the second one, without priority.
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)
    # Push the second one's timer, so it'll start now.
    {batch, batch2} =
      case Repo.all(Batch) do
        [batch1, batch2] ->
          if batch1.id == batch.id do
            {batch1, batch2}
          else
            {batch2, batch1}
          end
      end

    batch2
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    # Submit the third one, with medium priority.
    Batcher.handle_cast({:set_priority, patch3.id, 10}, proj.id)
    Batcher.handle_cast({:reviewed, patch3.id, "rvr"}, proj.id)
    # Push the third one's timer, so it'll start now.
    [batch3] =
      Repo.all(Batch)
      |> Enum.reject(&(&1.id == batch.id))
      |> Enum.reject(&(&1.id == batch2.id))

    batch3
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    # The first one should still be running
    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => [], 2 => [], 3 => []},
               statuses: %{
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running},
                 "P" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 3 => %Pr{
                   number: 3,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "P",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ],
                 3 => [
                   %GitHub.Commit{sha: "90ab", author_name: "c", author_email: "g"}
                 ]
               }
             }
           }

    # Finish the first batch. The third batch starts.
    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :ok
    batch2 = Repo.get!(Batch, batch2.id)
    assert batch2.state == :waiting
    batch3 = Repo.get!(Batch, batch3.id)
    assert batch3.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniN",
                 "staging" => "iniNP"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["iniN"]
                 },
                 "iniNP" => %{
                   commit_message:
                     "Merge #3\n\n3:  r=rvr a=[unknown]\n\n\n\nCo-authored-by: c <g>\n",
                   parents: ["iniN", "P"]
                 }
               },
               comments: %{1 => ["Build succeeded:\n  * ci"], 2 => [], 3 => []},
               statuses: %{
                 "N" => %{"bors" => :ok},
                 "iniN" => %{"bors" => :ok},
                 "O" => %{"bors" => :running},
                 "P" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 3 => %Pr{
                   number: 3,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "P",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ],
                 3 => [
                   %GitHub.Commit{sha: "90ab", author_name: "c", author_email: "g"}
                 ]
               }
             }
           }

    batch2
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch2 = Repo.get!(Batch, batch2.id)
    assert batch2.state == :waiting

    batch3 = Repo.get!(Batch, batch3.id)
    assert batch3.state == :running

    # Finish the higher-priority, third batch.
    Batcher.do_handle_cast({:status, {"iniNP", "ci", :ok, nil}}, proj.id)
    batch2 = Repo.get!(Batch, batch2.id)
    assert batch2.state == :running
    batch3 = Repo.get!(Batch, batch3.id)
    assert batch3.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniNP",
                 "staging" => "iniNPO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["iniN"]
                 },
                 "iniNP" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["iniNP"]
                 },
                 "iniNPO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n\nCo-authored-by: b <f>\n",
                   parents: ["iniNP", "O"]
                 }
               },
               comments: %{
                 1 => ["Build succeeded:\n  * ci"],
                 2 => [],
                 3 => ["Build succeeded:\n  * ci"]
               },
               statuses: %{
                 "iniN" => %{"bors" => :ok},
                 "iniNP" => %{"bors" => :ok},
                 "O" => %{"bors" => :running},
                 "P" => %{"bors" => :ok},
                 "N" => %{"bors" => :ok}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 3 => %Pr{
                   number: 3,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "P",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ],
                 3 => [
                   %GitHub.Commit{sha: "90ab", author_name: "c", author_email: "g"}
                 ]
               }
             }
           }
  end

  test "full runthrough with test failure", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}, "O" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}, "O" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Tell the batcher that the test suite failed.
    # It should send out an error, and start retrying.
    Batcher.do_handle_cast({:status, {"iniNO", "ci", :error, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 }
               },
               comments: %{
                 1 => ["Build failed (retrying...):\n  * ci"],
                 2 => ["Build failed (retrying...):\n  * ci"]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Kick off the new, replacement batch.
    [batch_lo, batch_hi] = ordered_batches(proj)

    batch_lo
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch_lo = Repo.get_by!(Batch, id: batch_lo.id)
    assert batch_lo.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{
                 1 => ["Build failed (retrying...):\n  * ci"],
                 2 => ["Build failed (retrying...):\n  * ci"]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Tell the batcher that the test suite failed.
    # It should out an error, and not retry
    # (because the batch has one item in it).
    Batcher.do_handle_cast({:status, {"iniN", "ci", :error, nil}}, proj.id)
    batch_lo = Repo.get!(Batch, batch_lo.id)
    assert batch_lo.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{
                 1 => [
                   "Build failed:\n  * ci\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "Build failed (retrying...):\n  * ci"
                 ],
                 2 => ["Build failed (retrying...):\n  * ci"]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "iniN" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Kick off the other replacement batch.
    batch_hi
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch_hi = Repo.get_by!(Batch, id: batch_hi.id)
    assert batch_hi.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["ini", "O"]
                 }
               },
               comments: %{
                 1 => [
                   "Build failed:\n  * ci\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "Build failed (retrying...):\n  * ci"
                 ],
                 2 => ["Build failed (retrying...):\n  * ci"]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "iniN" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Tell the batcher that the test suite failed.
    # It should send out an error, and not retry
    # (because the batch has one item in it).
    Batcher.do_handle_cast({:status, {"iniO", "ci", :error, nil}}, proj.id)
    batch_hi = Repo.get!(Batch, batch_hi.id)
    assert batch_hi.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["ini", "O"]
                 }
               },
               comments: %{
                 1 => [
                   "Build failed:\n  * ci\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "Build failed (retrying...):\n  * ci"
                 ],
                 2 => [
                   "Build failed:\n  * ci\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "Build failed (retrying...):\n  * ci"
                 ]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "iniN" => %{"bors" => :error},
                 "iniO" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # There should be no more items in the queue now
    [] = Repo.all(Batch.all_for_project(proj.id, :waiting))
  end

  test "full with differing branches", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "release"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => []},
               statuses: %{
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id, into_branch: "master")
    assert batch.state == :waiting
    # Polling at a later time kicks it off.
    # It should only kick off the first one, not the second.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :running
    assert batch.into_branch == "master"

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Fetch the second batch.
    # Also, set off its timer,
    # so that it'll start once the first one is finished.
    {batch, batch2} =
      case Repo.all(Batch) do
        [batch1, batch2] ->
          if batch1.id == batch.id do
            {batch1, batch2}
          else
            {batch2, batch1}
          end
      end

    assert batch2.into_branch == "release"

    batch2
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    # Finally, finish the first batch, causing the second to start.
    Batcher.do_handle_cast({:status, {"iniN", "ci", :ok, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniN",
                 "staging" => "releaseO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "release" => %{
                   commit_message: "[ci skip][skip ci][skip netlify]",
                   parents: ["release"]
                 },
                 "releaseO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["release", "O"]
                 }
               },
               comments: %{1 => ["Build succeeded:\n  * ci"], 2 => []},
               statuses: %{
                 "iniN" => %{"bors" => :ok},
                 "N" => %{"bors" => :ok},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }
  end

  test "full runthrough showing PR sorting", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"},
            %GitHub.Commit{sha: "abcd", author_name: "b", author_email: "f"},
            %GitHub.Commit{sha: "ef90", author_name: "c", author_email: "g"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"},
            %GitHub.Commit{sha: "ef90", author_name: "a", author_email: "e"},
            %GitHub.Commit{sha: "ef90", author_name: "d", author_email: "h"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => []},
               statuses: %{
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"},
                   %GitHub.Commit{sha: "abcd", author_name: "b", author_email: "f"},
                   %GitHub.Commit{sha: "ef90", author_name: "c", author_email: "g"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"},
                   %GitHub.Commit{sha: "ef90", author_name: "a", author_email: "e"},
                   %GitHub.Commit{sha: "ef90", author_name: "d", author_email: "h"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id, into_branch: "master")
    assert batch.state == :waiting
    # Polling at a later time kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :running
    assert batch.into_branch == "master"

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>" <>
                       "\nCo-authored-by: c <g>\nCo-authored-by: d <h>\n",
                   parents: ["ini", "N", "O"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"},
                   %GitHub.Commit{sha: "abcd", author_name: "b", author_email: "f"},
                   %GitHub.Commit{sha: "ef90", author_name: "c", author_email: "g"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"},
                   %GitHub.Commit{sha: "ef90", author_name: "a", author_email: "e"},
                   %GitHub.Commit{sha: "ef90", author_name: "d", author_email: "h"}
                 ]
               }
             }
           }

    # Finally, finish the batch.
    Batcher.do_handle_cast({:status, {"iniNO", "ci", :ok, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "iniNO",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>" <>
                       "\nCo-authored-by: c <g>\nCo-authored-by: d <h>\n",
                   parents: ["ini", "N", "O"]
                 }
               },
               comments: %{
                 1 => ["Build succeeded:\n  * ci"],
                 2 => ["Build succeeded:\n  * ci"]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :ok},
                 "N" => %{"bors" => :ok},
                 "O" => %{"bors" => :ok}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"},
                   %GitHub.Commit{sha: "abcd", author_name: "b", author_email: "f"},
                   %GitHub.Commit{sha: "ef90", author_name: "c", author_email: "g"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"},
                   %GitHub.Commit{sha: "ef90", author_name: "a", author_email: "e"},
                   %GitHub.Commit{sha: "ef90", author_name: "d", author_email: "h"}
                 ]
               }
             }
           }
  end

  test "full runthrough with test timeout", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}, "O" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 }
               },
               comments: %{1 => [], 2 => []},
               statuses: %{"N" => %{"bors" => :running}, "O" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Polling at a later time causes the test to time out.
    # It should send out an error, and start retrying.
    batch
    |> Batch.changeset(%{timeout_at: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniNO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 }
               },
               comments: %{
                 1 => [
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ],
                 2 => [
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Kick off the new, replacement batch.
    [batch_lo, batch_hi] = ordered_batches(proj)

    batch_lo
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch_lo = Repo.get_by!(Batch, id: batch_lo.id)
    assert batch_lo.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{
                 1 => [
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ],
                 2 => [
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "N" => %{"bors" => :running},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Polling at a later time causes the test to time out.
    # It should out an error, and not retry
    # (because the batch has one item in it).
    batch_lo
    |> Batch.changeset(%{timeout_at: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch_lo = Repo.get!(Batch, batch_lo.id)
    assert batch_lo.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 }
               },
               comments: %{
                 1 => [
                   "Timed out.\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ],
                 2 => [
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "iniN" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Kick off the other replacement batch.
    batch_hi
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch_hi = Repo.get_by!(Batch, id: batch_hi.id)
    assert batch_hi.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["ini", "O"]
                 }
               },
               comments: %{
                 1 => [
                   "Timed out.\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ],
                 2 => [
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "iniN" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :running}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # Polling at a later time causes the test to time out.
    # It should send out an error, and not retry
    # (because the batch has one item in it).
    batch_hi
    |> Batch.changeset(%{timeout_at: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch_hi = Repo.get!(Batch, batch_hi.id)
    assert batch_hi.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "staging" => "iniO"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniNO" => %{
                   commit_message:
                     "Merge #1 #2\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\nCo-authored-by: b <f>\n",
                   parents: ["ini", "N", "O"]
                 },
                 "iniN" => %{
                   commit_message:
                     "Merge #1\n\n1:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: a <e>\n",
                   parents: ["ini", "N"]
                 },
                 "iniO" => %{
                   commit_message:
                     "Merge #2\n\n2:  r=rvr a=[unknown]\n\n\n" <>
                       "\nCo-authored-by: b <f>\n",
                   parents: ["ini", "O"]
                 }
               },
               comments: %{
                 1 => [
                   "Timed out.\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ],
                 2 => [
                   "Timed out.\n\nFix if necessary, and then someone with permission can run `bors r+`. If nothing was pushed, `bors retry` runs it again.",
                   "This PR was included in a batch that timed out, it will be automatically retried"
                 ]
               },
               statuses: %{
                 "iniNO" => %{"bors" => :error},
                 "iniN" => %{"bors" => :error},
                 "iniO" => %{"bors" => :error},
                 "N" => %{"bors" => :error},
                 "O" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "N",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 },
                 2 => %Pr{
                   number: 2,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "O",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ],
                 2 => [
                   %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
                 ]
               }
             }
           }

    # There should be no more items in the queue now
    [] = Repo.all(Batch.all_for_project(proj.id, :waiting))
  end

  test "infer from .travis.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"staging.tmp" => %{".travis.yml" => ""}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{1 => []}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    [status] = Repo.all(Status)
    assert status.identifier == "continuous-integration/travis-ci/push"
  end

  test "infer from .github/bors.toml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"staging.tmp" => %{".github/bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{1 => [], 2 => []}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)
    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    [status] = Repo.all(Status)
    assert status.identifier == "ci"
  end

  test "set single patch", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:set_is_single, patch.id, true}, nil)
    assert Repo.one!(Patch).is_single == true
    Batcher.handle_cast({:set_is_single, patch.id, false}, nil)
    assert Repo.one!(Patch).is_single == false
    Batcher.handle_cast({:set_is_single, patch.id, true}, nil)
    assert Repo.one!(Patch).is_single == true
  end

  test "single patches get solo batched", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: :waiting,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id}
    |> Repo.insert!()

    Batcher.handle_cast({:set_is_single, patch2.id, true}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    projBatches = proj.id |> Batch.all_for_project() |> Repo.all()
    [patchBatch] = patch.id |> Batch.all_for_patch() |> Repo.all()
    [patch2Batch] = patch2.id |> Batch.all_for_patch() |> Repo.all()
    assert length(projBatches) == 2
    assert patchBatch.id != patch2Batch.id
  end

  test "single patches in solo batches stay solo batched", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        is_single: true
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: :waiting,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id}
    |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    projBatches = proj.id |> Batch.all_for_project() |> Repo.all()
    [patchBatch] = patch.id |> Batch.all_for_patch() |> Repo.all()
    [patch2Batch] = patch2.id |> Batch.all_for_patch() |> Repo.all()
    assert length(projBatches) == 2
    assert patchBatch.id != patch2Batch.id
  end

  test "singled patches in solo batches stay solo batched when bisected", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => [], 3 => [], 4 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          2 => %Pr{
            number: 2,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "O",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          3 => %Pr{
            number: 3,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "P",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          },
          4 => %Pr{
            number: 4,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "Q",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ],
          2 => [
            %GitHub.Commit{sha: "5678", author_name: "b", author_email: "f"}
          ],
          3 => [
            %GitHub.Commit{sha: "9101", author_name: "i", author_email: "m"}
          ],
          4 => [
            %GitHub.Commit{sha: "1121", author_name: "j", author_email: "m"}
          ]
        }
      }
    })

    patch1 =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch3 =
      %Patch{
        project_id: proj.id,
        pr_xref: 3,
        commit: "P",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch4 =
      %Patch{
        project_id: proj.id,
        pr_xref: 4,
        commit: "Q",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch1.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch3.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch4.id, "rvr"}, proj.id)
    Batcher.handle_cast({:set_is_single, patch1.id, true}, proj.id)
    Batcher.handle_cast({:reviewed, patch1.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    Batcher.do_handle_cast({:status, {"iniNOPQ", "ci", :error, nil}}, proj.id)
    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :error
    batches = ordered_batches(proj)
    assert length(batches) == 3
    patch1Batches = patch1.id |> Batch.all_for_patch() |> Repo.all()
    assert length(Enum.reject(patch1Batches, &(&1.state == :error))) == 1
  end

  test "max_batch_size is enforced", %{proj: proj} do
    bors_toml = ~s"""
    block_labels = ["no"]
    max_batch_size = 2
    """

    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{
          "N" => %{"bors.toml" => bors_toml},
          "O" => %{"bors.toml" => bors_toml},
          "P" => %{"bors.toml" => bors_toml}
        }
      }
    })

    patch1 =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch3 =
      %Patch{
        project_id: proj.id,
        pr_xref: 3,
        commit: "P",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch1.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)
    Batcher.handle_cast({:reviewed, patch3.id, "rvr"}, proj.id)

    proj_batches = proj.id |> Batch.all_for_project() |> Repo.all() |> Repo.preload(:patches)
    [patch1_batch] = patch1.id |> Batch.all_for_patch() |> Repo.all()
    [patch2_batch] = patch2.id |> Batch.all_for_patch() |> Repo.all()
    [patch3_batch] = patch3.id |> Batch.all_for_patch() |> Repo.all()
    assert length(proj_batches) == 2
    assert patch1_batch.id == patch2_batch.id
    assert patch2_batch.id != patch3_batch.id
  end

  test "sets patch priorities", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:set_priority, patch.id, 10}, nil)
    assert Repo.one!(Patch).priority == 10
  end

  test "puts batches with lower priorities on hold", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: :running,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id}
    |> Repo.insert!()

    Batcher.handle_cast({:set_priority, patch2.id, 10}, proj.id)
    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)

    assert Repo.one!(
             from(b in Batch,
               where: b.id == ^batch.id
             )
           ).state == :waiting

    assert Repo.one!(from(b in Batch, where: b.id == ^batch.id)).priority == 0
    assert Repo.one!(from(b in Patch, where: b.id == ^patch.id)).priority == 0
    assert Repo.one!(from(b in Batch, where: b.id != ^batch.id)).priority == 10
  end

  test "allow raising a batch priority late", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    patch2 =
      %Patch{
        project_id: proj.id,
        pr_xref: 2,
        commit: "O",
        into_branch: "master"
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: :running,
        into_branch: "master"
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id}
    |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch2.id, "rvr"}, proj.id)
    Batcher.handle_cast({:set_priority, patch2.id, 10}, nil)

    assert Repo.one!(
             from(b in Batch,
               where: b.id == ^batch.id
             )
           ).state == :waiting

    assert Repo.one!(from(b in Batch, where: b.id == ^batch.id)).priority == 0
    assert Repo.one!(from(b in Patch, where: b.id == ^patch.id)).priority == 0
    assert Repo.one!(from(b in Batch, where: b.id != ^batch.id)).priority == 10
  end

  test "sort_batches() handles priorities too", %{proj: proj} do
    t1 =
      ~N[2000-01-01 23:00:07]
      |> DateTime.from_naive!("Etc/UTC")
      |> DateTime.to_unix()

    t2 =
      ~N[2000-01-10 23:00:07]
      |> DateTime.from_naive!("Etc/UTC")
      |> DateTime.to_unix()

    batch =
      %Batch{
        project_id: proj.id,
        state: :waiting,
        into_branch: "master",
        last_polled: t1
      }
      |> Repo.insert!()

    batch2 =
      %Batch{
        project_id: proj.id,
        state: :waiting,
        into_branch: "master",
        last_polled: t2
      }
      |> Repo.insert!()

    batch3 =
      %Batch{
        project_id: proj.id,
        state: :waiting,
        into_branch: "master",
        priority: 10
      }
      |> Repo.insert!()

    sorted = Batcher.sort_batches([batch, batch2, batch3])
    assert sorted == {:waiting, [batch3, batch, batch2]}
  end

  test "does not enqueue closed PR on review", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        open: false
      }
      |> Repo.insert!()

    # Attempt to review a closed patch
    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    # Ensure no batches or links were created for this patch
    assert Repo.all(
             from(b in Batch, where: b.project_id == ^proj.id and b.state in [:waiting, :running])
           ) == []

    assert Repo.all(from(l in LinkPatchBatch, where: l.patch_id == ^patch.id)) == []
  end

  test "purges closed patches before starting a waiting batch (early cancel)", %{proj: proj} do
    # Create a closed patch linked into a waiting batch
    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master",
        open: false
      }
      |> Repo.insert!()

    batch =
      %Batch{
        project_id: proj.id,
        state: :waiting,
        into_branch: "master",
        last_polled: DateTime.to_unix(DateTime.utc_now(), :second) - 100
      }
      |> Repo.insert!()

    %LinkPatchBatch{patch_id: patch.id, batch_id: batch.id, reviewer: "rvr"}
    |> Repo.insert!()

    # Trigger a single poll cycle; should early-cancel the batch without touching GitHub
    Batcher.handle_info({:poll, :once}, proj.id)

    # The link should be removed
    assert Repo.all(from(l in LinkPatchBatch, where: l.batch_id == ^batch.id)) == []
    # The batch should be marked canceled (not deleted by early-cancel path)
    assert Repo.get!(Batch, batch.id).state == :canceled
  end

  test "gather_co_authors() collects unique commit authors", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        comments: %{1 => [], 2 => []},
        statuses: %{},
        files: %{},
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1", author_name: "Foo", author_email: "foo"},
            %GitHub.Commit{sha: "2", author_name: "Bar", author_email: "bar"}
          ],
          2 => [
            %GitHub.Commit{sha: "3", author_name: "Bar", author_email: "other"},
            %GitHub.Commit{sha: "4", author_name: "Foo", author_email: "foo"}
          ]
        }
      }
    })

    patch = %Patch{
      project_id: proj.id,
      pr_xref: 1,
      commit: "N",
      into_branch: "master"
    }

    patch2 = %Patch{
      project_id: proj.id,
      pr_xref: 2,
      commit: "O",
      into_branch: "master"
    }

    batch = %Batch{
      project: proj,
      state: 0,
      into_branch: "master"
    }

    link = %LinkPatchBatch{patch: patch, batch: batch}
    link2 = %LinkPatchBatch{patch: patch2, batch: batch}

    assert Batcher.gather_co_authors(batch, [link, link2]) == [
             "Foo <foo>",
             "Bar <bar>",
             "Bar <other>"
           ]
  end

  test "posts message if patch has ci skip", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{"iniN" => %{}},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        title: "[ci skip][skip ci][skip netlify]",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    state = GitHub.ServerMock.get_state()
    comments = state[{{:installation, 91}, 14}].comments[1]

    assert comments == [
             "This PR's title or body contains the CI-skip marker `[ci skip][skip ci][skip netlify]`, so CI won't run and the bors build would time out. Remove the marker before running bors."
           ]
  end

  test "full desync detection", %{proj: proj} do
    # Projects are created with a "waiting" state
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Mess",
            state: :open,
            base_ref: "master",
            head_sha: "X",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => "", "staging.tmp" => ""},
               commits: %{},
               comments: %{1 => []},
               statuses: %{"N" => %{"bors" => :running}},
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "X",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting
    # Polling at a later time (yeah, I'm setting the clock back to do it)
    # kicks it off.
    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)
    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :error

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{"master" => "ini", "staging" => ""},
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]}
               },
               comments: %{
                 1 => [
                   "Synchronization error: the pull request's head commit changed after it was approved (most likely a new push), so the built batch no longer matches the current code and bors did not merge it. Re-run `bors r+` once the PR is ready."
                 ]
               },
               statuses: %{
                 "N" => %{"bors" => :error}
               },
               files: %{"staging.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}},
               pulls: %{
                 1 => %Pr{
                   number: 1,
                   title: "Test",
                   body: "Mess",
                   state: :open,
                   base_ref: "master",
                   head_sha: "X",
                   head_ref: "update",
                   base_repo_id: 14,
                   head_repo_id: 14,
                   merged: false
                 }
               },
               pr_commits: %{
                 1 => [
                   %GitHub.Commit{sha: "1234", author_name: "a", author_email: "e"}
                 ]
               }
             }
           }

    # There should be no more items in the queue now
    [] = Repo.all(Batch.all_for_project(proj.id, :waiting))
  end

  test "marks batch as error when squash create_commit fails", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "staging" => "",
          "staging.tmp" => "",
          "staging-squash-merge.tmp" => ""
        },
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{
          "staging.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"},
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{
              sha: "c1",
              author_name: "Ada",
              author_email: "ada@example.com",
              commit_message: "feat: add stuff",
              tree_sha: "t1"
            }
          ]
        }
      },
      users: %{
        "ada" => %FullUser{
          id: 42,
          login: "ada",
          avatar_url: "https://example.com",
          email: "ada@example.com",
          name: "Ada"
        }
      },
      create_commit_error: 1
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :error

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    assert repo.statuses["N"]["bors"] == :error
    assert repo.branches["staging"] == ""
  end

  test "marks batch as error when squash metadata fetch fails", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "staging" => "",
          "staging.tmp" => "",
          "staging-squash-merge.tmp" => ""
        },
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{
          "staging.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"},
            merged: false
          }
        },
        pr_commits: %{}
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :error

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    assert repo.statuses["N"]["bors"] == :error
    assert repo.branches["staging"] == ""
  end

  test "uses PR author fallback when squash user lookup returns nil", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "staging" => "",
          "staging.tmp" => "",
          "staging-squash-merge.tmp" => ""
        },
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        files: %{
          "staging.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Test",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"},
            merged: false
          }
        },
        pr_commits: %{
          1 => [
            %GitHub.Commit{
              sha: "c1",
              author_name: "Ada",
              author_email: "ada@example.com",
              commit_message: "feat: add stuff",
              tree_sha: "t1"
            }
          ]
        }
      }
    })

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        commit: "N",
        into_branch: "master"
      }
      |> Repo.insert!()

    Batcher.handle_cast({:reviewed, patch.id, "rvr"}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :waiting

    batch
    |> Batch.changeset(%{last_polled: 0})
    |> Repo.update!()

    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.get_by!(Batch, project_id: proj.id)
    assert batch.state == :running

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]
    assert repo.branches["staging"] == "iniN"
    assert repo.statuses["N"]["bors"] == :running
  end

  test "keeps running batch alive when get_commit_status fails during poll", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{},
        statuses: %{}
      },
      get_commit_status_error: 1
    })

    batch =
      %Batch{
        project_id: proj.id,
        state: :running,
        into_branch: "master",
        commit: "Z",
        last_polled: 0,
        timeout_at: DateTime.to_unix(DateTime.utc_now(), :second) + 3600
      }
      |> Repo.insert!()

    %Status{
      batch_id: batch.id,
      identifier: "ci",
      url: nil,
      state: :running
    }
    |> Repo.insert!()

    Batcher.handle_info({:poll, :once}, proj.id)

    batch = Repo.get!(Batch, batch.id)
    assert batch.state == :running
    assert batch.last_polled > 0

    [status] = Repo.all(Status.all_for_batch(batch.id))
    assert status.state == :running
  end

  defp ordered_batches(proj) do
    Batch.all_for_project(proj.id, :waiting)
    |> join(:inner, [b], l in assoc(b, :patches))
    |> join(:inner, [_, l], patch in assoc(l, :patch))
    |> order_by([_, _, p], p.commit)
    |> preload([b, l, p], patches: {l, patch: p})
    |> Repo.all()
  end
end
