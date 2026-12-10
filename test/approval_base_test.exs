defmodule BorsNG.ApprovalBaseTest do
  @moduledoc """
  An approval is for the pull request into the base it had when it was given.

  An approval is of a pull request's changes, and what those are depends on
  its base: a pull request into `side` shows what it adds to `side`, and
  merged into `master` it brings everything that `side` has and `master`
  lacks. Its author may change the base at any time. Here the pull request
  is into `side` when it is approved.

  Every event arrives as a webhook, as in approved_head_test.exs, whose
  helpers these follow. The prerun poll is a timer of a minute: the tests
  send its message themselves.
  """

  use BorsNG.ConnCase

  alias BorsNG.Command
  alias BorsNG.Database.Batch
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkMemberProject
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.LinkUserProject
  alias BorsNG.Database.Log
  alias BorsNG.Database.Patch
  alias BorsNG.Database.PatchBundle
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.GitHub
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Message
  alias BorsNG.WebhookController

  @inst 98
  @repo 28
  @conn {{:installation, @inst}, @repo}

  @build_toml ~s/status = ["ci"]\n/

  # A head's own configuration that makes the preflight wait: a PR status
  # that the head has not got.
  @waiting_toml ~s"""
  status = ["ci"]
  pr_status = ["pr-ci"]
  """

  @h1 "h1"

  @waiting Message.generate_message({:preflight, :waiting})
  @base_changed Message.generate_message({:approval_base_changed, "side"})
  @retargeted_since Message.generate_message({:retry_refused, :retargeted_since, "side"})

  setup do
    inst = Repo.insert!(%Installation{installation_xref: @inst})

    proj =
      Repo.insert!(%Project{
        installation_id: inst.id,
        repo_xref: @repo,
        name: "example/base",
        staging_branch: "staging",
        trying_branch: "trying"
      })

    reviewer = Repo.insert!(%User{user_xref: 301, login: "reviewer"})
    member = Repo.insert!(%User{user_xref: 302, login: "member"})
    author = Repo.insert!(%User{user_xref: 303, login: "pr_author"})

    Repo.insert!(%LinkUserProject{user_id: reviewer.id, project_id: proj.id})
    Repo.insert!(%LinkMemberProject{user_id: member.id, project_id: proj.id})

    patch =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 1,
        title: "T",
        body: "B",
        commit: @h1,
        into_branch: "side",
        head_ref: "feature",
        author_id: author.id,
        open: true
      })

    put_mock(@build_toml)

    {:ok, proj: proj, patch: patch, reviewer: reviewer, member: member, author: author}
  end

  # `h1_toml` is the head's own bors.toml, which the preflight reads.
  defp put_mock(h1_toml) do
    GitHub.ServerMock.put_state(%{
      @conn => %{
        branches: %{
          "master" => "ini",
          "side" => "sid",
          "staging" => "",
          "staging.tmp" => "",
          "trying" => "",
          "trying.tmp" => ""
        },
        commits: %{},
        comments: %{1 => []},
        statuses: %{},
        labels: %{1 => []},
        files: %{
          "master" => %{"bors.toml" => @build_toml},
          "side" => %{"bors.toml" => @build_toml},
          @h1 => %{"bors.toml" => h1_toml},
          "staging.tmp" => %{"bors.toml" => @build_toml},
          "trying.tmp" => %{"bors.toml" => @build_toml}
        },
        pr_files: %{1 => ["src/A.lean"]},
        compare: %{},
        pulls: %{1 => pr("side")},
        pr_commits: %{
          1 => [%GitHub.Commit{sha: @h1, author_name: "a", author_email: "e"}]
        }
      }
    })
  end

  defp update_mock(fun) do
    state = GitHub.ServerMock.get_state()
    GitHub.ServerMock.put_state(Map.update!(state, @conn, fun))
  end

  defp set_status(commit, statuses), do: update_mock(&put_in(&1, [:statuses, commit], statuses))

  defp mock, do: Map.fetch!(GitHub.ServerMock.get_state(), @conn)
  defp branch(name), do: mock().branches[name]
  defp comments, do: mock().comments[1]

  defp pr(base) do
    %GitHub.Pr{
      number: 1,
      title: "T",
      body: "B",
      state: :open,
      base_ref: base,
      head_sha: @h1,
      head_ref: "feature",
      base_repo_id: @repo,
      head_repo_id: @repo,
      user: %GitHub.User{id: 303, login: "pr_author"},
      merged: false,
      draft: false
    }
  end

  # -- webhooks --------------------------------------------------------------

  # The author changes the pull request's base, as GitHub's "Edit" allows.
  defp retarget(from, to) do
    update_mock(&put_in(&1, [:pulls, 1], pr(to)))

    body = %{
      "repository" => %{"id" => @repo},
      "action" => "edited",
      "changes" => %{"base" => %{"ref" => %{"from" => from}}},
      "pull_request" => %{
        "number" => 1,
        "title" => "T",
        "body" => "B",
        "state" => "open",
        "draft" => false,
        "base" => %{"ref" => to, "repo" => %{"id" => @repo}},
        "head" => %{"sha" => @h1, "ref" => "feature", "repo" => %{"id" => @repo}},
        "merged_at" => nil,
        "mergeable" => true,
        "user" => %{"id" => 303, "login" => "pr_author", "avatar_url" => "U"}
      }
    }

    assert 200 == webhook("pull_request", body).status
  end

  # What bors does when it queues a stacked bundle: it moves a member's base
  # on GitHub and records the move on the row, with the base it moved from.
  defp bors_retargets(patch, from, to) do
    update_mock(&put_in(&1, [:pulls, 1], pr(to)))

    Patch
    |> Repo.get!(patch.id)
    |> Patch.changeset(%{into_branch: to, retargeted_from: from})
    |> Repo.update!()
  end

  defp say(user, text) do
    body = %{
      "repository" => %{"id" => @repo},
      "action" => "created",
      "issue" => %{"number" => 1, "draft" => false, "pull_request" => %{}},
      "comment" => %{
        "body" => text,
        "user" => %{"id" => user.user_xref, "login" => user.login, "avatar_url" => "U"}
      }
    }

    webhook("issue_comment", body)
  end

  defp webhook(event, body) do
    build_conn()
    |> put_req_header("x-github-event", event)
    |> post("/webhook/github", body)
  end

  # -- waiting on the workers --------------------------------------------------

  defp await_background_tasks do
    [BorsNG.WebhookController.TaskSupervisor, BorsNG.Worker.Syncer.Supervisor]
    |> Enum.flat_map(&Task.Supervisor.children/1)
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(fn ref -> assert_receive {:DOWN, ^ref, :process, _, _}, 10_000 end)
  end

  defp batcher(proj), do: Batcher.Registry.get(proj.id)

  defp settle(proj) do
    await_background_tasks()
    sync_with(batcher(proj))
    await_background_tasks()
  end

  # Waits for a worker to handle what is already in its mailbox. A batcher
  # with nothing left to do stops itself.
  defp sync_with(pid) do
    :sys.get_state(pid, 10_000)
  catch
    :exit, {:normal, _} -> :ok
    :exit, {:noproc, _} -> :ok
  end

  # What the timer set when the wait began sends: the approval (the name it
  # is given under, and no giver) and the patch as the batcher had it then.
  defp fire_poll(proj, reviewer, armed) do
    pid = batcher(proj)
    send(pid, {:prerun_poll, 1, {{reviewer, nil}, armed}})
    settle(proj)
  end

  # Sends `poll` as its timer would, and returns the next poll that the
  # batcher sets, or nil if it sets none: whether the wait goes on.
  defp fire_and_catch(proj, poll) do
    pid = batcher(proj)
    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [:global])
    :erlang.trace(pid, true, [:call])

    try do
      send(pid, poll)
      settle(proj)

      receive do
        {:trace, ^pid, :call, {:erlang, :send_after, [_, _, {:prerun_poll, _, _} = next | _]}} ->
          next
      after
        200 -> nil
      end
    after
      :erlang.trace(pid, false, [:call])
      :erlang.trace_pattern({:erlang, :send_after, :_}, false, [:global])
    end
  end

  defp poll_batcher(proj) do
    Repo.update_all(Batch, set: [last_polled: 0])
    pid = batcher(proj)
    send(pid, {:poll, :once})
    sync_with(pid)
  end

  # The patch's link to a batch that is waiting or running, if any, with the
  # batch: its `into_branch` is where the batch will be merged.
  defp queued_link(patch) do
    Repo.one(
      from(l in LinkPatchBatch,
        join: b in Batch,
        on: b.id == l.batch_id,
        where: l.patch_id == ^patch.id and b.state in [^:waiting, ^:running],
        preload: [:patch, :batch]
      )
    )
  end

  # Starts the waiting batch, then reports CI's result for the staging commit.
  defp build(proj, ci) do
    poll_batcher(proj)
    staged = branch("staging")
    set_status(staged, %{"ci" => ci})
    poll_batcher(proj)
    staged
  end

  # `approver` says `bors r+` while the pull request is into `side`, and bors
  # waits to queue it.
  defp approve_and_wait(proj, patch, approver) do
    put_mock(@waiting_toml)
    say(approver, "bors r+")
    settle(proj)
    assert nil == queued_link(patch)
    assert @waiting in comments()
    Repo.get!(Patch, patch.id)
  end

  # `approver` says `bors r+` while the pull request is into `side`, the
  # batch is built on `side`, and CI fails: the approval is in no batch.
  defp approve_and_fail(proj, patch, approver) do
    say(approver, "bors r+")
    settle(proj)
    assert %{batch: %{into_branch: "side"}} = queued_link(patch)
    assert build(proj, :error) == "sid" <> @h1
    assert nil == queued_link(patch)
  end

  # -- a base that the author changes after the approval -----------------------

  describe "an approval given while the pull request was into `side`, whose author then changes the base to `master`" do
    test "while bors waits to queue it: the wait ends, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)
      assert armed.into_branch == "side"

      retarget("side", "master")
      settle(proj)

      set_status(@h1, %{"pr-ci" => :ok})
      fire_poll(proj, "reviewer", armed)

      assert nil == queued_link(patch)
      assert @base_changed in comments()
      poll_batcher(proj)
      assert branch("master") == "ini"
      assert branch("side") == "sid"
    end

    test "while bors waits to queue it, and is approved again: the new approval is queued into `master`, and the old wait says nothing",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      retarget("side", "master")
      settle(proj)
      set_status(@h1, %{"pr-ci" => :ok})

      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)

      fire_poll(proj, "reviewer", armed)

      refute @base_changed in comments()
      assert %{batch: %{into_branch: "master"}} = queued_link(patch)
    end

    test "while bors waits to queue it, and is approved again while that waits too: the old wait says nothing",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      retarget("side", "master")
      settle(proj)

      say(reviewer, "bors r+")
      settle(proj)
      assert nil == queued_link(patch)

      fire_poll(proj, "reviewer", armed)

      refute @base_changed in comments()
      assert nil == queued_link(patch)
    end

    test "after a failed build: a member's retry does not queue it",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)

      retarget("side", "master")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @retargeted_since in comments()
    end

    test "after a failed build: an r+ given for `master` is queued into `master`, and a retry repeats it",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)

      retarget("side", "master")
      settle(proj)

      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)
      assert build(proj, :error) == "ini" <> @h1

      say(member, "bors retry")
      settle(proj)

      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)
    end

    test "between the command and the queue: the command given the patch into `side` queues nothing",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      seen = patch
      Repo.update!(Patch.changeset(patch, %{into_branch: "master"}))

      Command.run(%Command{
        project: proj,
        commenter: reviewer,
        comment: "bors r+",
        pr_xref: 1,
        patch: seen,
        is_draft: false
      })

      settle(proj)

      assert nil == queued_link(patch)
      assert @base_changed in comments()
    end

    test "while its bundle waits for another member's approval: the held approval is dropped, and bors says so",
         %{proj: proj, patch: patch} do
      bundle = Repo.insert!(PatchBundle.new(proj.id))

      patch
      |> Patch.changeset(%{bundle_id: bundle.id, bundle_reviewer: "reviewer"})
      |> Repo.update!()

      retarget("side", "master")
      settle(proj)

      assert %{into_branch: "master", bundle_reviewer: nil} = Repo.get!(Patch, patch.id)

      assert WebhookController.base_changed_message("side", "master", [:held_approval]) in comments()
    end

    test "while it is queued: it is merged into `side`, which it was approved for",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      say(reviewer, "bors r+")
      settle(proj)
      assert %{batch: %{into_branch: "side"}} = queued_link(patch)

      retarget("side", "master")
      settle(proj)

      assert %{batch: %{into_branch: "side"}} = queued_link(patch)
      assert build(proj, :ok) == "sid" <> @h1
      assert branch("side") == "sid" <> @h1
      assert branch("master") == "ini"
    end
  end

  # -- a base that is the approval's again, or that bors moved -----------------

  describe "an approval given while the pull request was into `side`" do
    test "is repeated by a retry once the base is `side` again",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)

      retarget("side", "master")
      retarget("master", "side")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert %{reviewer: "reviewer", batch: %{into_branch: "side"}} = queued_link(patch)
    end

    # bors moves the base of a stacked bundle's member when it queues the
    # bundle, and records the base it moved it from.
    test "is repeated by a retry after bors itself moved the base",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      bors_retargets(patch, "side", "master")

      say(member, "bors retry")
      settle(proj)

      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)
    end

    test "is queued by its wait after bors itself moved the base",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)
      bors_retargets(patch, "side", "master")

      set_status(@h1, %{"pr-ci" => :ok})
      fire_poll(proj, "reviewer", armed)

      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)
    end

    # Each poll sets the next with the patch the wait began with, not the row
    # as that poll read it: the approval was given for the base it had then.
    test "is queued by its wait after bors itself moved the base, at a later poll",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)
      bors_retargets(patch, "side", "master")

      # The status is still pending: the wait goes on.
      next = fire_and_catch(proj, {:prerun_poll, 1, {{"reviewer", nil}, armed}})
      assert {:prerun_poll, 2, _} = next
      assert nil == queued_link(patch)

      set_status(@h1, %{"pr-ci" => :ok})
      send(batcher(proj), next)
      settle(proj)

      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)
    end

    test "is not repeated after bors moved the base and its author then moved it again",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      bors_retargets(patch, "side", "master")

      update_mock(&put_in(&1, [:branches, "other"], "oth"))
      retarget("master", "other")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @retargeted_since in comments()
    end
  end

  describe "what names no base" do
    test "an approval logged with a head and no base is not repeated by a retry",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      Repo.insert!(%Log{patch_id: patch.id, user_id: reviewer.id, cmd: :activate, commit: @h1})

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert Message.generate_message({:retry_refused, :head_unknown}) in comments()
    end
  end

  test "the new replies cannot be parsed as commands" do
    for reply <- [
          @base_changed,
          @retargeted_since,
          Message.generate_message({:retry_refused, :head_unknown}),
          WebhookController.base_changed_message("side", "master", [:held_approval]),
          WebhookController.base_changed_message("side", "master", [:delegations, :held_approval])
        ] do
      assert [] == Command.parse(reply)
    end
  end
end
