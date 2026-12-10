defmodule BorsNG.Worker.AttemptorTest do
  use BorsNG.Worker.TestCase

  import BorsNG.WorkerCasts

  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Database.Attempt
  alias BorsNG.Database.AttemptStatus
  alias BorsNG.Database.Context.Logging
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.GitHub
  alias BorsNG.GitHub.Commit
  alias BorsNG.GitHub.FullUser
  alias BorsNG.GitHub.Pr
  alias BorsNG.GitHub.User, as: GitHubUser

  setup do
    inst =
      %Installation{installation_xref: 91}
      |> Repo.insert!()

    proj =
      %Project{
        installation_id: inst.id,
        repo_xref: 14,
        staging_branch: "staging",
        trying_branch: "trying"
      }
      |> Repo.insert!()

    {:ok, inst: inst, proj: proj}
  end

  def new_patch(proj, pr_xref, commit) do
    %Patch{
      project_id: proj.id,
      pr_xref: pr_xref,
      into_branch: "master",
      commit: commit
    }
    |> Repo.insert!()
  end

  def new_attempt(patch, state) do
    %Attempt{patch_id: patch.id, state: state, into_branch: "master"}
    |> Repo.insert!()
  end

  defp try_commit_message(patch, reviewer, arguments) do
    patch = Repo.preload(patch, :author)
    link = %LinkPatchBatch{patch: patch, reviewer: reviewer}
    template = "Try ${PR_REFS}#{try_arguments_suffix(arguments)}"

    Batcher.Message.generate_commit_message(
      [link],
      nil,
      [],
      template
    )
  end

  defp try_arguments_suffix(arguments) do
    case arguments do
      "" -> ":"
      nil -> ":"
      _ -> ":#{arguments}"
    end
  end

  test "rejects running patches", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{},
        files: %{}
      }
    })

    patch = new_patch(proj, 1, nil)
    _attempt = new_attempt(patch, 0)
    Attemptor.handle_cast(tried(patch.id, ""), proj.id)
    state = GitHub.ServerMock.get_state()

    assert state == %{
             {{:installation, 91}, 14} => %{
               branches: %{},
               commits: %{},
               comments: %{
                 1 => ["## try\n\nAlready running a review"]
               },
               pr_commits: %{1 => []},
               statuses: %{},
               files: %{}
             }
           }
  end

  test "infer from .travis.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{".travis.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/travis-ci/push"
  end

  test "infer from .travis.yml and appveyor.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{".travis.yml" => "", "appveyor.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    statuses = Repo.all(AttemptStatus)

    assert Enum.any?(
             statuses,
             &(&1.identifier == "continuous-integration/travis-ci/push")
           )

    assert Enum.any?(
             statuses,
             &(&1.identifier == "continuous-integration/appveyor/branch")
           )
  end

  test "an interrupted attempt reclaims its statuses instead of duplicating them",
       %{proj: proj} do
    # setup_statuses/2 writes the attempt's rows before the caller commits the
    # attempt to :running, so an attemptor that dies in between leaves a
    # :waiting attempt whose rows are already written. attempt_statuses has no
    # unique index on (identifier, attempt_id), so re-inserting them would not
    # raise -- it would silently double every row, double-counting in
    # summary_database_statuses/1 and listing each status twice in the report.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => []},
        pr_commits: %{1 => [], 2 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci", "cd" ]/}}
      }
    })

    running_patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(running_patch.id, ""), proj.id)
    assert Repo.get_by!(Attempt, patch_id: running_patch.id).state == :running

    # The attempt behind it in the queue, left mid-start by the interruption.
    queued_patch = new_patch(proj, 2, "O")

    queued =
      queued_patch
      |> Attempt.new("")
      |> Repo.insert!()

    Repo.insert!(%AttemptStatus{
      attempt_id: queued.id,
      identifier: "ci",
      url: nil,
      state: :error
    })

    assert Repo.get!(Attempt, queued.id).state == :waiting

    # Completing the running attempt starts the queued one.
    GitHub.ServerMock.put_state(
      GitHub.ServerMock.get_state()
      |> put_in([{{:installation, 91}, 14}, :statuses], %{"iniN" => [{"ci", :ok}, {"cd", :ok}]})
    )

    Attempt
    |> Repo.get_by!(patch_id: running_patch.id)
    |> Attempt.changeset(%{last_polled: 0})
    |> Repo.update!()

    Attemptor.handle_info(:poll, proj.id)

    assert Repo.get!(Attempt, queued.id).state == :running

    statuses = Repo.all(AttemptStatus.all_for_attempt(queued.id))

    # Each configured status once, and the stale :error -- which described a
    # trying commit that no longer exists -- is gone.
    assert statuses |> Enum.map(& &1.identifier) |> Enum.sort() == ["cd", "ci"]
    assert Enum.all?(statuses, &(&1.state == :running))
  end

  test "respects use_squash_merge for try commits", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{
          1 => [
            %Commit{
              sha: "c1",
              author_name: "Ada",
              author_email: "ada@example.com",
              commit_message: "feat: add stuff",
              tree_sha: "t1"
            }
          ]
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Add feature",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"}
          }
        },
        statuses: %{"iniN" => []},
        files: %{
          "trying.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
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
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, ""), proj.id)
    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    assert repo.branches["trying"] == "iniN"

    expected_message =
      Batcher.Message.generate_squash_commit_message(
        repo.pulls[1],
        repo.pr_commits[1],
        "ada@example.com",
        "Ada",
        nil
      )

    assert repo.commits["iniN"].commit_message == expected_message
  end

  test "says so and marks attempt as error when the try merge conflicts", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{}
      },
      :merge_conflict => 0
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, ""), proj.id)

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :error

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]
    assert repo.branches["trying"] == ""

    assert repo.comments[1] == [
             "## try\n\nMerge conflict.\n\nMerge or rebase `master` into this PR and resolve the conflict, then run `bors try` again."
           ]
  end

  test "marks attempt as error when squash create_commit fails", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{
          1 => [
            %Commit{
              sha: "c1",
              author_name: "Ada",
              author_email: "ada@example.com",
              commit_message: "feat: add stuff",
              tree_sha: "t1"
            }
          ]
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Add feature",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"}
          }
        },
        statuses: %{"iniN" => []},
        files: %{
          "trying.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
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

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, ""), proj.id)

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :error
    assert Repo.all(AttemptStatus) == []

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]
    assert repo.branches["trying"] == ""
    assert repo.comments[1] == []
  end

  test "marks attempt as error when squash metadata fetch fails", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{},
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Add feature",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"}
          }
        },
        statuses: %{"iniN" => []},
        files: %{
          "trying.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
        }
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, ""), proj.id)

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :error
    assert Repo.all(AttemptStatus) == []
  end

  test "uses PR author fallback when squash user lookup returns nil", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{
          1 => [
            %Commit{
              sha: "c1",
              author_name: "Ada",
              author_email: "ada@example.com",
              commit_message: "feat: add stuff",
              tree_sha: "t1"
            }
          ]
        },
        pulls: %{
          1 => %Pr{
            number: 1,
            title: "Add feature",
            body: "Body",
            state: :open,
            base_ref: "master",
            head_sha: "N",
            head_ref: "update",
            base_repo_id: 14,
            head_repo_id: 14,
            user: %GitHubUser{id: 42, login: "ada", avatar_url: "https://example.com"}
          }
        },
        statuses: %{"iniN" => []},
        files: %{
          "trying.tmp" => %{
            "bors.toml" => ~s"""
            status = [ "ci/test" ]
            use_squash_merge = true
            """
          }
        }
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, ""), proj.id)

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]
    assert repo.branches["trying"] == "iniN"
    assert Map.has_key?(repo.commits, "iniN")
  end

  test "infer from .appveyor.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{".appveyor.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/appveyor/branch"
  end

  test "infer from circle.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"circle.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "ci/circleci"
  end

  test "infer from jet-steps.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"jet-steps.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/codeship"
  end

  test "infer from jet-steps.json", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"jet-steps.json" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/codeship"
  end

  test "infer from codeship-steps.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"codeship-steps.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/codeship"
  end

  test "infer from codeship-steps.json", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"codeship-steps.json" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/codeship"
  end

  test "infer from .semaphore/semaphore.yml", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{".semaphore/semaphore.yml" => ""}}
      }
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    [status] = Repo.all(AttemptStatus)
    assert status.identifier == "continuous-integration/semaphoreci"
  end

  test "full runthrough (with polling fallback)", %{proj: proj} do
    # Attempts start running immediately
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    patch = new_patch(proj, 1, "N")
    commit_message = try_commit_message(patch, "try", "test")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => []},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
             }
           }

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running
    # Polling should not change that.
    Attemptor.handle_info(:poll, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => []},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
             }
           }

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running
    # Mark the CI as having finished.
    # At this point, just running should still do nothing.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "trying" => "iniN"
        },
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
        },
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => [{"ci", :ok}]},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    Attemptor.handle_info(:poll, proj.id)
    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => [{"ci", :ok}]},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
             }
           }

    # Finally, an actual poll should finish it.
    attempt
    |> Attempt.changeset(%{last_polled: 0})
    |> Repo.update!()

    Attemptor.handle_info(:poll, proj.id)
    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => ["## try\n\nBuild succeeded:\n  * ci"]},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => [{"ci", :ok}]},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
             }
           }
  end

  test "attempt completes successfully when GitHub comment posting fails", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      },
      post_comment_error: 100
    })

    patch = new_patch(proj, 1, "N")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running

    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "iniN"},
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{
            commit_message: try_commit_message(patch, "try", "test"),
            parents: ["ini", "N"]
          }
        },
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => [{"ci", :ok}]},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      },
      post_comment_error: 100
    })

    attempt
    |> Attempt.changeset(%{last_polled: 0})
    |> Repo.update!()

    Attemptor.handle_info(:poll, proj.id)
    attempt = Repo.get_by!(Attempt, patch_id: patch.id)

    # Attempt should complete as :ok even though the result comment couldn't be posted.
    assert attempt.state == :ok

    state = GitHub.ServerMock.get_state()
    repo = state[{{:installation, 91}, 14}]

    # No comment was posted — all post_comment calls failed.
    assert repo.comments[1] == []
  end

  test "try commit message uses batcher formatting", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{
          1 => [
            %GitHub.Commit{
              sha: "N",
              author_name: "Co Author",
              author_email: "co-author@example.com"
            }
          ]
        },
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    author =
      %User{login: "patch-author", user_xref: 101}
      |> Repo.insert!()

    reviewer =
      %User{login: "reviewer", user_xref: 102}
      |> Repo.insert!()

    patch =
      %Patch{
        project_id: proj.id,
        pr_xref: 1,
        into_branch: "master",
        commit: "N",
        title: "Add feature",
        body: "Body line",
        author_id: author.id
      }
      |> Repo.insert!()

    Logging.log_cmd(patch, reviewer, {:try, "test"})
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)

    commit_message =
      GitHub.ServerMock.get_state()
      |> get_in([{{:installation, 91}, 14}, :commits, "iniN", :commit_message])

    assert String.starts_with?(commit_message, "Try #1:test")
    assert commit_message =~ "1: Add feature r=reviewer a=patch-author"
    assert commit_message =~ "Body line"
    assert commit_message =~ "Co-authored-by: Co Author <co-author@example.com>"
  end

  test "cancelling defuses polling", %{proj: proj} do
    # Attempts start running immediately
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    patch = new_patch(proj, 1, "N")
    commit_message = try_commit_message(patch, "try", "test")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => []},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
             }
           }

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running
    # Cancel.
    Attemptor.handle_cast({:cancel, patch.id}, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => []},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
             }
           }

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :canceled
    # Mark the CI as having finished.
    # At this point, just running should still do nothing.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "trying" => "iniN"
        },
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
        },
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => [{"ci", :ok}]},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    # Polling should not change the result after cancelling.
    attempt
    |> Attempt.changeset(%{last_polled: 0})
    |> Repo.update!()

    Attemptor.handle_info(:poll, proj.id)
    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :canceled

    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "trying" => "iniN"
        },
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
        },
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => [{"ci", :ok}]},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })
  end

  test "full runthrough (with wildcard)", %{proj: proj} do
    # Attempts start running immediately
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}}
      }
    })

    patch = new_patch(proj, 1, "N")
    commit_message = try_commit_message(patch, "try", "test")
    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => []},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}}
             }
           }

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running
    # Polling should not change that.
    Attemptor.handle_info(:poll, proj.id)

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => []},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}}
             }
           }

    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running
    # Mark the CI as having finished.
    # At this point, just running should still do nothing.
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{
          "master" => "ini",
          "trying" => "iniN"
        },
        commits: %{
          "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
          "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
        },
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => [{"ci", :ok}]},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}}
      }
    })

    Attemptor.handle_info(:poll, proj.id)
    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :running

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => []},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => [{"ci", :ok}]},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}}
             }
           }

    # Finally, an actual poll should finish it.
    attempt
    |> Attempt.changeset(%{last_polled: 0})
    |> Repo.update!()

    Attemptor.handle_info(:poll, proj.id)
    attempt = Repo.get_by!(Attempt, patch_id: patch.id)
    assert attempt.state == :ok

    assert GitHub.ServerMock.get_state() == %{
             {{:installation, 91}, 14} => %{
               branches: %{
                 "master" => "ini",
                 "trying" => "iniN"
               },
               commits: %{
                 "ini" => %{commit_message: "[ci skip][skip ci][skip netlify]", parents: ["ini"]},
                 "iniN" => %{commit_message: commit_message, parents: ["ini", "N"]}
               },
               comments: %{1 => ["## try\n\nBuild succeeded:\n  * ci"]},
               pr_commits: %{1 => []},
               statuses: %{"iniN" => [{"ci", :ok}]},
               files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "c%" ]/}}
             }
           }
  end

  test "posts message if patch has ci skip", %{proj: proj} do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => []},
        pr_commits: %{1 => []},
        statuses: %{"iniN" => []},
        files: %{"trying.tmp" => %{"circle.yml" => ""}}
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

    Attemptor.handle_cast(tried(patch.id, "test"), proj.id)
    state = GitHub.ServerMock.get_state()
    comments = state[{{:installation, 91}, 14}].comments[1]

    assert comments == [
             "## try\n\nThis PR's title or body contains the CI-skip marker `[ci skip][skip ci][skip netlify]`, so CI won't run and the bors build would time out. Remove the marker before running bors."
           ]
  end

  # -- a waiting try builds the head it was asked for ----------------------------

  # Three pull requests, at N, O and P. The first's try runs; the other two
  # wait behind it, in the order they were asked.
  defp three_tries(proj) do
    GitHub.ServerMock.put_state(%{
      {{:installation, 91}, 14} => %{
        branches: %{"master" => "ini", "trying" => "", "trying.tmp" => ""},
        commits: %{},
        comments: %{1 => [], 2 => [], 3 => []},
        pr_commits: %{1 => [], 2 => [], 3 => []},
        statuses: %{},
        files: %{"trying.tmp" => %{"bors.toml" => ~s/status = [ "ci" ]/}}
      }
    })

    patches = for {xref, head} <- [{1, "N"}, {2, "O"}, {3, "P"}], do: new_patch(proj, xref, head)
    Enum.each(patches, &Attemptor.handle_cast(tried(&1.id, ""), proj.id))
    assert [:running, :waiting, :waiting] == Enum.map(patches, &attempt_state/1)
    patches
  end

  defp attempt_state(patch), do: Repo.get_by!(Attempt, patch_id: patch.id).state

  # CI passes the running try's build, whose commit on `trying` is `commit`:
  # the callback that completes it starts the next waiting try.
  defp pass_build(proj, commit) do
    Attemptor.handle_cast({:status, {commit, "ci", :ok, nil}}, proj.id)
    GitHub.ServerMock.get_state()[{{:installation, 91}, 14}]
  end

  # A push's cancel is a cast, and one cast while the attemptor completes a
  # try is handled after the callback that starts the next waiting try: the
  # row has the new head, and the waiting try has not been cancelled.
  test "a waiting try whose pull request has another head when it starts is not built, and the next waiting try is",
       %{proj: proj} do
    [_first, second, third] = three_tries(proj)
    Repo.update!(Patch.changeset(second, %{commit: "O2"}))

    repo = pass_build(proj, "iniN")

    refute Map.has_key?(repo.commits, "iniO2")
    assert :canceled == attempt_state(second)

    assert ["## try\n\n" <> Batcher.Message.generate_message(:try_head_moved)] ==
             repo.comments[2]

    assert :running == attempt_state(third)
    assert repo.branches["trying"] == "iniP"

    # The push's cancel then finds nothing to cancel.
    Attemptor.handle_cast({:cancel, second.id}, proj.id)
    assert :canceled == attempt_state(second)
    assert :running == attempt_state(third)
  end

  test "a waiting try whose pull request has the same head when it starts is built from that head",
       %{proj: proj} do
    [_first, second, third] = three_tries(proj)

    repo = pass_build(proj, "iniN")

    assert :running == attempt_state(second)
    assert repo.branches["trying"] == "iniO"
    assert %{parents: ["ini", "O"]} = repo.commits["iniO"]
    assert :waiting == attempt_state(third)
    assert [] == repo.comments[2]
  end

  # An attempt made before bors recorded the head a try was asked for starts
  # as it did then, from the head its pull request has.
  test "a waiting try with no recorded head is built from the head its pull request has",
       %{proj: proj} do
    [_first, second, third] = three_tries(proj)
    Repo.delete_all(from(a in Attempt, where: a.patch_id in ^[second.id, third.id]))
    _attempt = new_attempt(second, 0)
    Repo.update!(Patch.changeset(second, %{commit: "O2"}))

    repo = pass_build(proj, "iniN")

    assert :running == attempt_state(second)
    assert repo.branches["trying"] == "iniO2"
  end
end
