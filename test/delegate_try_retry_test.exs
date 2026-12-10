defmodule BorsNG.DelegateTryRetryTest do
  @moduledoc """
  `bors try` and `bors retry` against a delegation restricted to paths.

  Every event arrives as a webhook, as in production, so each is handled in
  a task of its own. A `synchronize` starts the push-path invalidator in the
  background; to hold it, the tests suspend the GitHub mock before the push.
  The invalidator then waits on its first call to GitHub (the base branch's
  `bors.toml`) and cannot revoke anything until the mock resumes. A comment
  is taken in the meantime: its permission check needs no call to GitHub.
  """

  use BorsNG.ConnCase

  alias BorsNG.Command
  alias BorsNG.Database.Attempt
  alias BorsNG.Database.Batch
  alias BorsNG.Database.Context.Logging
  alias BorsNG.Database.Context.Permission
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkMemberProject
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.LinkUserProject
  alias BorsNG.Database.Log
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.Database.UserPatchDelegation
  alias BorsNG.GitHub
  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Message

  @inst 97
  @repo 27
  @conn {{:installation, @inst}, @repo}

  # The base branch's configuration: a delegate may change sources and docs.
  @restrict_toml ~s"""
  status = ["ci"]
  [delegation]
  restrict_to_paths = ["src/**", "docs/**"]
  """

  @build_toml ~s/status = ["ci"]\n/

  # h1 changes only src/; h2 adds a workflow, outside the delegation's paths.
  @h1 "h1"
  @h2 "h2"
  @workflow ".github/workflows/ci.yml"

  setup do
    inst = Repo.insert!(%Installation{installation_xref: @inst})

    proj =
      Repo.insert!(%Project{
        installation_id: inst.id,
        repo_xref: @repo,
        name: "example/delegated",
        staging_branch: "staging",
        trying_branch: "trying"
      })

    reviewer = Repo.insert!(%User{user_xref: 101, login: "reviewer"})
    member = Repo.insert!(%User{user_xref: 102, login: "member"})
    author = Repo.insert!(%User{user_xref: 103, login: "pr_author"})

    Repo.insert!(%LinkUserProject{user_id: reviewer.id, project_id: proj.id})
    Repo.insert!(%LinkMemberProject{user_id: member.id, project_id: proj.id})

    patch =
      Repo.insert!(%Patch{
        project_id: proj.id,
        pr_xref: 1,
        title: "T",
        body: "B",
        commit: @h1,
        into_branch: "master",
        head_ref: "feature",
        author_id: author.id,
        open: true
      })

    put_mock()

    # A comment whose handler waits on the held mock is answered 202 after
    # this long, and carries on; `settle/1` waits for it.
    reply_timeout = Application.get_env(:bors, :webhook_reply_timeout_ms)
    Application.put_env(:bors, :webhook_reply_timeout_ms, 50)

    on_exit(fn ->
      # A failing test must not leave the mock suspended for the next one.
      if pid = Process.whereis(BorsNG.GitHub), do: :sys.resume(pid)

      if reply_timeout,
        do: Application.put_env(:bors, :webhook_reply_timeout_ms, reply_timeout),
        else: Application.delete_env(:bors, :webhook_reply_timeout_ms)
    end)

    {:ok, proj: proj, patch: patch, reviewer: reviewer, member: member, author: author}
  end

  defp put_mock(opts \\ []) do
    GitHub.ServerMock.put_state(%{
      @conn => %{
        branches: %{
          "master" => "ini",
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
          "master" => %{"bors.toml" => @restrict_toml},
          "staging.tmp" => %{"bors.toml" => @build_toml},
          "trying.tmp" => %{"bors.toml" => @build_toml}
        },
        # The pull request's own file list, and what changed between commits.
        pr_files: %{1 => ["src/A.lean", @workflow]},
        compare: %{{@h1, @h2} => [@workflow]},
        compare_error: Keyword.get(opts, :compare_error, false),
        pulls: %{1 => pr(@h1)},
        pr_commits: %{
          1 => [%GitHub.Commit{sha: @h2, author_name: "a", author_email: "e"}]
        }
      }
    })
  end

  defp update_mock(fun) do
    state = GitHub.ServerMock.get_state()
    GitHub.ServerMock.put_state(Map.update!(state, @conn, fun))
  end

  # GitHub's view of the pull request's head, which the batcher reads live at
  # staging. Set before the `synchronize` that reports it, as GitHub would.
  defp live_head(head), do: update_mock(&put_in(&1, [:pulls, 1], pr(head)))

  defp mock, do: Map.fetch!(GitHub.ServerMock.get_state(), @conn)
  defp branch(name), do: mock().branches[name]
  defp comments, do: mock().comments[1]
  defp commented?(text), do: Enum.any?(comments(), &(&1 =~ text))

  defp pr(head) do
    %GitHub.Pr{
      number: 1,
      title: "T",
      body: "B",
      state: :open,
      base_ref: "master",
      head_sha: head,
      head_ref: "feature",
      base_repo_id: @repo,
      head_repo_id: @repo,
      user: %GitHub.User{id: 103, login: "pr_author"},
      merged: false,
      draft: false
    }
  end

  defp delegate!(user, patch) do
    Permission.delegate(user, patch,
      expires_at:
        NaiveDateTime.utc_now()
        |> NaiveDateTime.add(86_400, :second)
        |> NaiveDateTime.truncate(:second),
      delegated_at_commit: @h1
    )
  end

  # -- webhooks --------------------------------------------------------------

  defp push(head) do
    body = %{
      "repository" => %{"id" => @repo},
      "action" => "synchronize",
      "pull_request" => %{
        "number" => 1,
        "title" => "T",
        "body" => "B",
        "state" => "open",
        "draft" => false,
        "base" => %{"ref" => "master", "repo" => %{"id" => @repo}},
        "head" => %{"sha" => head, "ref" => "feature", "repo" => %{"id" => @repo}},
        "merged_at" => nil,
        "mergeable" => true,
        "user" => %{"id" => 103, "login" => "pr_author", "avatar_url" => "U"}
      }
    }

    handled("pull_request", body)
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

  # Sends the event and waits for its handler. The request answers 200 if
  # the handler finishes within the deadline, 50 ms here, and 202 if not:
  # the handler then carries on, and this waits for it, and for nothing
  # else, so that the test asserts what the event did.
  defp handled(event, body) do
    supervisor = BorsNG.WebhookController.TaskSupervisor
    running = Task.Supervisor.children(supervisor)
    conn = webhook(event, body)
    assert conn.status in [200, 202]

    (Task.Supervisor.children(supervisor) -- running)
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(fn ref -> assert_receive {:DOWN, ^ref, :process, _, _}, 10_000 end)

    conn
  end

  # -- waiting on the workers --------------------------------------------------

  defp hold_github, do: :sys.suspend(BorsNG.GitHub)
  defp release_github, do: :sys.resume(BorsNG.GitHub)

  # The push-path invalidator started, and is blocked on the held mock.
  defp invalidator_waiting? do
    BorsNG.Worker.Syncer.Supervisor
    |> Task.Supervisor.children()
    |> Enum.any?(fn pid ->
      {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)
      Enum.any?(stack, &match?({BorsNG.Worker.DelegationInvalidator, _, _, _}, &1))
    end)
  end

  # Webhook handlers answered 202; the invalidator and the try's lint.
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

  defp poll_batcher(proj) do
    Repo.update_all(Batch, set: [last_polled: 0])
    pid = batcher(proj)
    send(pid, {:poll, :once})
    sync_with(pid)
  end

  defp delegations, do: Repo.all(UserPatchDelegation)

  defp attempts(patch), do: Repo.all(Attempt.all_for_patch(patch.id, :incomplete))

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

  defp batch_state, do: Repo.one!(from(b in Batch, order_by: [desc: b.id], limit: 1)).state

  # Starts the waiting batch, then reports CI's result for the staging commit.
  defp build(proj, ci) do
    poll_batcher(proj)
    staged = branch("staging")
    update_mock(&put_in(&1, [:statuses, staged], %{"ci" => ci}))
    poll_batcher(proj)
    staged
  end

  defp approve_and_queue(proj, patch, approver) do
    say(approver, "bors r+")
    settle(proj)
    assert %{reviewer: login} = queued_link(patch)
    assert login == approver.login
  end

  @pushed_since Message.generate_message({:retry_refused, :pushed_since, @h1})

  # -- a delegate's `bors try` -----------------------------------------------

  describe "a delegate's try" do
    test "after a push out of the paths and before the revocation lands, it is refused and revokes",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      live_head(@h2)
      hold_github()
      push(@h2)
      say(delegate, "bors try")

      # The comment was taken while the invalidator waited on GitHub, and its
      # gate is waiting on GitHub in turn.
      assert [_] = delegations()
      assert invalidator_waiting?()

      release_github()
      settle(proj)

      assert [] == attempts(patch)
      assert branch("trying") == ""
      assert [] == delegations()
      assert commented?("Delegation for @pr_author revoked")
    end

    test "once the revocation has landed, it is denied",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      live_head(@h2)
      push(@h2)
      settle(proj)
      assert [] == delegations()

      say(delegate, "bors try")
      settle(proj)

      assert [] == attempts(patch)
      assert commented?("Permission denied")
      assert branch("trying") == ""
    end

    test "when the push-path check fails open, it is refused and the delegation kept",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(compare_error: true)
      delegate!(delegate, patch)

      live_head(@h2)
      push(@h2)
      settle(proj)
      assert [_] = delegations()

      say(delegate, "bors try")
      settle(proj)

      assert [] == attempts(patch)
      assert branch("trying") == ""
      assert commented?("Couldn't start a try via delegation")
      assert [_] = delegations()
    end

    test "at a head within the paths, it builds",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      say(delegate, "bors try")
      settle(proj)

      assert branch("trying") == "ini" <> @h1
      assert [%Attempt{state: :running}] = attempts(patch)
      assert [_] = delegations()
    end

    # The gate checked the head the comment saw. A push that lands while it
    # asks GitHub must not get its head built in that one's place.
    test "is not started when the head moved after the check",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      seen = patch
      Repo.update!(Patch.changeset(patch, %{commit: @h2}))

      Command.run(%Command{
        project: proj,
        commenter: delegate,
        comment: "bors try",
        pr_xref: 1,
        patch: seen,
        is_draft: false
      })

      settle(proj)

      assert [] == attempts(patch)
      assert branch("trying") == ""
      assert commented?("Not started: this pull request was pushed to")
    end

    # The gate read the delegation against the `bors.toml` of the base the
    # comment saw. A change of base that lands while it asks GitHub must not
    # get the try built into a base whose configuration it did not read.
    test "is not started when the base changed after the check",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      update_mock(&put_in(&1, [:branches, "other"], "oth"))
      seen = patch
      Repo.update!(Patch.changeset(patch, %{into_branch: "other"}))

      Command.run(%Command{
        project: proj,
        commenter: delegate,
        comment: "bors try",
        pr_xref: 1,
        patch: seen,
        is_draft: false
      })

      settle(proj)

      assert [] == attempts(patch)
      assert branch("trying") == ""
      assert commented?(Message.generate_message({:try_base_changed, "master"}))
    end

    # bors moves a stacked bundle's member to the bundle's target when it
    # queues the bundle, and keeps the base it moved it from.
    test "is started when bors itself moved the base after the check",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      update_mock(&put_in(&1, [:branches, "other"], "oth"))
      seen = patch
      Repo.update!(Patch.changeset(patch, %{into_branch: "other", retargeted_from: "master"}))

      Command.run(%Command{
        project: proj,
        commenter: delegate,
        comment: "bors try",
        pr_xref: 1,
        patch: seen,
        is_draft: false
      })

      settle(proj)

      assert [%Attempt{state: :running, into_branch: "other"}] = attempts(patch)
      assert branch("trying") == "oth" <> @h1
    end

    test "a project member's try is not gated",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)

      live_head(@h2)
      push(@h2)
      settle(proj)

      say(member, "bors try")
      settle(proj)

      assert branch("trying") == "ini" <> @h2
      assert [%Attempt{state: :running}] = attempts(patch)
    end
  end

  # -- `bors retry` ------------------------------------------------------------

  describe "a member's retry, with no delegation" do
    test "after a push, it does not replay a reviewer's r+ at the new head",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_queue(proj, patch, reviewer)

      live_head(@h2)
      push(@h2)
      settle(proj)
      assert nil == queued_link(patch)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @pushed_since in comments()
      assert branch("master") == "ini"
    end

    test "after a failed build and then a push, it does not replay the r+",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_queue(proj, patch, reviewer)
      assert build(proj, :error) == "ini" <> @h1
      assert batch_state() == :error

      live_head(@h2)
      push(@h2)
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @pushed_since in comments()
    end

    # The ordinary use of retry.
    test "after a failed build with no push, it replays the r+ at the approved head",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_queue(proj, patch, reviewer)
      assert build(proj, :error) == "ini" <> @h1

      # The mock names a merge by its parents: move master, so the rebuild's
      # staging commit is not the failed one's.
      update_mock(&put_in(&1, [:branches, "master"], "ini2"))

      say(member, "bors retry")
      settle(proj)

      link = queued_link(patch)
      assert link.reviewer == "reviewer"
      assert link.patch.commit == @h1
      assert build(proj, :ok) == "ini2" <> @h1
      assert branch("master") == "ini2" <> @h1
    end

    test "does not replay an approval logged before bors recorded heads",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      Repo.insert!(%Log{patch_id: patch.id, user_id: reviewer.id, cmd: :activate, commit: nil})

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert Message.generate_message({:retry_refused, :head_unknown}) in comments()
    end
  end

  describe "a delegate's retry" do
    test "after a push out of the paths and before the revocation lands, it does not re-queue their r+",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      approve_and_queue(proj, patch, delegate)

      live_head(@h2)
      hold_github()
      push(@h2)
      say(delegate, "bors retry")
      assert [_] = delegations()
      assert invalidator_waiting?()

      release_github()
      settle(proj)

      assert [] == delegations()
      assert nil == queued_link(patch)
      assert @pushed_since in comments()
      assert branch("master") == "ini"
    end

    test "after a failed build and a push out of the paths, in the same window, it does not re-queue their r+",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      approve_and_queue(proj, patch, delegate)
      assert build(proj, :error) == "ini" <> @h1

      live_head(@h2)
      hold_github()
      push(@h2)
      say(delegate, "bors retry")
      release_github()
      settle(proj)

      assert [] == delegations()
      assert nil == queued_link(patch)
      assert @pushed_since in comments()
    end

    test "when the push-path check fails open, neither r+ nor retry queues the new head",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      approve_and_queue(proj, patch, delegate)

      update_mock(&Map.put(&1, :compare_error, true))
      live_head(@h2)
      push(@h2)
      settle(proj)
      assert [_] = delegations()

      say(delegate, "bors r+")
      settle(proj)
      assert nil == queued_link(patch)
      assert commented?("Couldn't approve via delegation")

      say(delegate, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert @pushed_since in comments()
    end

    # A replayed try is asked for by whoever retries, and meets their gate.
    test "of their own try, after a push that fails the check open, is refused",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      say(delegate, "bors try")
      settle(proj)
      assert branch("trying") == "ini" <> @h1

      update_mock(&Map.put(&1, :compare_error, true))
      live_head(@h2)
      push(@h2)
      settle(proj)
      assert [] == attempts(patch)
      assert [_] = delegations()

      say(delegate, "bors retry")
      settle(proj)

      assert [] == attempts(patch)
      assert branch("trying") == "ini" <> @h1
      assert commented?("Couldn't start a try via delegation")
    end
  end

  describe "the log" do
    test "records the head and the base a command was given for",
         %{patch: patch, reviewer: reviewer} do
      Logging.log_cmd(patch, reviewer, :activate)

      assert {%User{login: "reviewer"}, :activate, @h1, "master"} =
               Logging.most_recent_replayable(patch)

      assert {%User{login: "reviewer"}, :activate} = Logging.most_recent_cmd(patch)
    end
  end

  test "the new replies cannot be parsed as commands" do
    for msg <- [
          @pushed_since,
          Message.generate_message({:retry_refused, :head_unknown}),
          Message.generate_message(:try_head_moved),
          Message.generate_message({:try_base_changed, "master"})
        ] do
      assert [] == Command.parse(msg), msg
    end
  end
end
