defmodule BorsNG.ApprovalEndTest do
  @moduledoc """
  What ends an approval that is in no batch: one that a failed build left for
  `bors retry` to repeat, one that bors waits to queue (the prerun poll), and
  one held for its bundle while the rest of the bundle is approved.

  Every event arrives as a webhook, as in delegation_standing_test.exs, whose
  helpers these follow. The prerun poll is a timer of a minute: the tests
  catch the message the batcher sets it with, and send it themselves.
  """

  use BorsNG.ConnCase

  alias BorsNG.Database.Batch
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkMemberProject
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.LinkUserProject
  alias BorsNG.Database.Log
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.GitHub
  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Message

  @inst 98
  @repo 28
  @conn {{:installation, @inst}, @repo}

  # The base branch's configuration: a delegate may change sources and docs.
  @base_toml ~s"""
  status = ["ci"]
  [delegation]
  restrict_to_paths = ["src/**", "docs/**"]
  """

  # A head's own configuration that makes the preflight wait: a PR status
  # that the head has not got.
  @waiting_toml ~s"""
  status = ["ci"]
  pr_status = ["pr-ci"]
  """

  @build_toml ~s/status = ["ci"]\n/

  # Pull request #1 is at h1, delegated at h0; #2 is at g1.
  @h0 "h0"
  @h1 "h1"
  @g1 "g1"
  @source "src/A.lean"

  @waiting Message.generate_message({:preflight, :waiting})
  @duplicate Message.generate_message({:preflight, :duplicate})
  @nothing_to_retry "Nothing to retry."

  setup do
    inst = Repo.insert!(%Installation{installation_xref: @inst})

    proj =
      Repo.insert!(%Project{
        installation_id: inst.id,
        repo_xref: @repo,
        name: "example/ended",
        staging_branch: "staging",
        trying_branch: "trying"
      })

    reviewer = Repo.insert!(%User{user_xref: 401, login: "reviewer"})
    member = Repo.insert!(%User{user_xref: 402, login: "member"})
    author = Repo.insert!(%User{user_xref: 403, login: "pr_author"})
    other = Repo.insert!(%User{user_xref: 404, login: "other"})

    Repo.insert!(%LinkUserProject{user_id: reviewer.id, project_id: proj.id})
    Repo.insert!(%LinkMemberProject{user_id: member.id, project_id: proj.id})

    patch = insert_patch(proj, 1, @h1, author)

    put_mock(h1: @build_toml)

    reply_timeout = Application.get_env(:bors, :webhook_reply_timeout_ms)
    Application.put_env(:bors, :webhook_reply_timeout_ms, 50)

    on_exit(fn ->
      if reply_timeout,
        do: Application.put_env(:bors, :webhook_reply_timeout_ms, reply_timeout),
        else: Application.delete_env(:bors, :webhook_reply_timeout_ms)
    end)

    {:ok,
     proj: proj, patch: patch, reviewer: reviewer, member: member, author: author, other: other}
  end

  defp insert_patch(proj, number, head, author) do
    Repo.insert!(%Patch{
      project_id: proj.id,
      pr_xref: number,
      title: "T#{number}",
      body: "B",
      commit: head,
      into_branch: "master",
      head_ref: "feature-#{number}",
      author_id: author.id,
      open: true
    })
  end

  # `:h1` and `:g1` are the bors.toml at each head, which the preflight
  # reads; other options are the mock's error knobs.
  defp put_mock(opts) do
    {tomls, knobs} = Keyword.split(opts, [:h1, :g1])

    GitHub.ServerMock.put_state(
      Map.merge(
        %{
          @conn => %{
            branches: %{
              "master" => "ini",
              "staging" => "",
              "staging.tmp" => "",
              "trying" => "",
              "trying.tmp" => ""
            },
            commits: %{},
            comments: %{1 => [], 2 => []},
            statuses: %{},
            labels: %{1 => [], 2 => []},
            files: %{
              "master" => %{"bors.toml" => @base_toml},
              @h1 => %{"bors.toml" => Keyword.get(tomls, :h1, @build_toml)},
              @g1 => %{"bors.toml" => Keyword.get(tomls, :g1, @build_toml)},
              "staging.tmp" => %{"bors.toml" => @build_toml},
              "trying.tmp" => %{"bors.toml" => @build_toml}
            },
            pr_files: %{1 => [@source], 2 => [@source]},
            compare: %{{@h0, @h1} => [@source]},
            pulls: %{1 => pr(1), 2 => pr(2)},
            pr_commits: %{
              1 => [%GitHub.Commit{sha: @h1, author_name: "a", author_email: "e"}],
              2 => [%GitHub.Commit{sha: @g1, author_name: "a", author_email: "e"}]
            }
          }
        },
        Map.new(knobs)
      )
    )
  end

  defp update_mock(fun) do
    state = GitHub.ServerMock.get_state()
    GitHub.ServerMock.put_state(Map.update!(state, @conn, fun))
  end

  defp set_status(commit, statuses), do: update_mock(&put_in(&1, [:statuses, commit], statuses))

  defp mock, do: Map.fetch!(GitHub.ServerMock.get_state(), @conn)
  defp branch(name), do: mock().branches[name]
  defp comments(number \\ 1), do: mock().comments[number]

  defp pr(number, fields \\ []) do
    struct!(
      %GitHub.Pr{
        number: number,
        title: "T#{number}",
        body: "B",
        state: :open,
        base_ref: "master",
        head_sha: if(number == 1, do: @h1, else: @g1),
        head_ref: "feature-#{number}",
        base_repo_id: @repo,
        head_repo_id: @repo,
        user: %GitHub.User{id: 403, login: "pr_author"},
        merged: false,
        draft: false
      },
      fields
    )
  end

  # -- webhooks --------------------------------------------------------------

  # A `pull_request` event on #1, after GitHub's own view of the pull request
  # has changed the same way: `fields` are those of `GitHub.Pr`.
  defp pr_event(action, fields \\ []) do
    pr = pr(1, fields)
    update_mock(&put_in(&1, [:pulls, 1], pr))

    body = %{
      "repository" => %{"id" => @repo},
      "action" => action,
      "pull_request" => %{
        "number" => 1,
        "title" => pr.title,
        "body" => "B",
        "state" => Atom.to_string(pr.state),
        "draft" => pr.draft,
        "base" => %{"ref" => pr.base_ref, "repo" => %{"id" => @repo}},
        "head" => %{"sha" => pr.head_sha, "ref" => pr.head_ref, "repo" => %{"id" => @repo}},
        "merged_at" => if(pr.merged, do: "2026-12-06T00:00:00Z", else: nil),
        "mergeable" => true,
        "user" => %{"id" => 403, "login" => "pr_author", "avatar_url" => "U"}
      }
    }

    assert 200 == webhook("pull_request", body).status
  end

  defp say(user, text, number \\ 1) do
    body = %{
      "repository" => %{"id" => @repo},
      "action" => "created",
      "issue" => %{"number" => number, "draft" => false, "pull_request" => %{}},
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
  defp attemptor(proj), do: Attemptor.Registry.get(proj.id)

  defp settle(proj) do
    await_background_tasks()
    sync_with(batcher(proj))
    sync_with(attemptor(proj))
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

  # The message of the prerun poll that the batcher sets while `fun` runs, or
  # nil if it sets none.
  defp poll_set(proj, fun) do
    pid = batcher(proj)
    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [:global])
    :erlang.trace(pid, true, [:call])

    try do
      fun.()

      receive do
        {:trace, ^pid, :call, {:erlang, :send_after, [_, _, {:prerun_poll, _, _} = msg | _]}} ->
          msg
      after
        200 -> nil
      end
    after
      :erlang.trace(pid, false, [:call])
      :erlang.trace_pattern({:erlang, :send_after, :_}, false, [:global])
    end
  end

  # Sends the poll as its timer would, and returns the next one it sets.
  defp fire(proj, poll) do
    poll_set(proj, fn ->
      send(batcher(proj), poll)
      settle(proj)
    end)
  end

  defp poll_batcher(proj) do
    Repo.update_all(Batch, set: [last_polled: 0])
    pid = batcher(proj)
    send(pid, {:poll, :once})
    sync_with(pid)
  end

  # The patch's link to a batch that is waiting or running, if any.
  defp queued_link(patch) do
    Repo.one(
      from(l in LinkPatchBatch,
        join: b in Batch,
        on: b.id == l.batch_id,
        where: l.patch_id == ^patch.id and b.state in [^:waiting, ^:running],
        preload: [:patch]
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

  # `approver` says `bors r+` at h1, the batch is built, and CI fails: the
  # approval is in no batch any more.
  defp approve_and_fail(proj, patch, approver) do
    say(approver, "bors r+")
    settle(proj)
    assert %{reviewer: login} = queued_link(patch)
    assert login == approver.login
    assert build(proj, :error) == "ini" <> @h1
    assert nil == queued_link(patch)
  end

  # `approver` says `bors r+` at h1, whose own bors.toml makes bors wait for a
  # PR status. Returns the poll that the wait set.
  defp approve_and_wait(proj, patch, approver) do
    put_mock(h1: @waiting_toml)
    poll = poll_set(proj, fn -> say(approver, "bors r+") && settle(proj) end)
    assert nil == queued_link(patch)
    assert @waiting in comments()
    assert {:prerun_poll, 1, _} = poll
    poll
  end

  # -- A. a close or a draft ----------------------------------------------------

  # A close that is not a merge, and a draft, end the approval as `bors r-`
  # does.
  describe "a reviewer's approval after a failed build, at the same head and base" do
    test "closed and reopened: a member's retry finds nothing to repeat",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)

      pr_event("closed", state: :closed)
      settle(proj)
      pr_event("reopened")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @nothing_to_retry in comments()

      # A fresh approval is queued.
      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer", patch: %{commit: @h1}} = queued_link(patch)
    end

    test "made a draft and then ready for review: a member's retry finds nothing to repeat",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)

      pr_event("converted_to_draft", draft: true)
      settle(proj)
      pr_event("ready_for_review")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @nothing_to_retry in comments()

      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer", patch: %{commit: @h1}} = queued_link(patch)
    end

    test "merged by bors: the close logs nothing",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      say(reviewer, "bors r+")
      settle(proj)
      assert build(proj, :ok) == "ini" <> @h1
      logged = Repo.all(Log)

      pr_event("closed", state: :closed, merged: true)
      settle(proj)

      assert logged == Repo.all(Log)
    end
  end

  # As after `bors r-`, which stops a retry of a try as well.
  test "a try before a close and a reopen is not repeated by a retry",
       %{proj: proj, member: member} do
    say(member, "bors try")
    settle(proj)
    assert branch("trying") == "ini" <> @h1

    pr_event("closed", state: :closed)
    settle(proj)
    pr_event("reopened")
    settle(proj)

    update_mock(&put_in(&1, [:branches, "trying"], ""))
    say(member, "bors retry")
    settle(proj)

    assert @nothing_to_retry in comments()
    assert branch("trying") == ""
  end

  describe "a reviewer's approval while bors waits to queue it" do
    test "made a draft: the wait ends at its next poll, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      poll = approve_and_wait(proj, patch, reviewer)

      pr_event("converted_to_draft", draft: true)
      settle(proj)

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      poll_batcher(proj)
      assert branch("staging") == ""
    end

    test "made a draft and then ready for review: the wait ends at its next poll, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      poll = approve_and_wait(proj, patch, reviewer)

      pr_event("converted_to_draft", draft: true)
      settle(proj)
      pr_event("ready_for_review")
      settle(proj)

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      poll_batcher(proj)
      assert branch("master") == "ini"
    end

    test "closed: the wait ends with the message for a duplicate request",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      poll = approve_and_wait(proj, patch, reviewer)

      pr_event("closed", state: :closed)
      settle(proj)

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      assert @duplicate in comments()
    end

    test "closed and reopened: the wait ends at its next poll, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      poll = approve_and_wait(proj, patch, reviewer)

      pr_event("closed", state: :closed)
      settle(proj)
      pr_event("reopened")
      settle(proj)

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      refute @duplicate in comments()
    end
  end
end
