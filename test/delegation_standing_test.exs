defmodule BorsNG.DelegationStandingTest do
  @moduledoc """
  What is left of an approval when its giver can no longer give it, and what
  a delegation covers when the pull request's base is changed.

  Every event arrives as a webhook, as in delegate_try_retry_test.exs. To
  hold a check that calls GitHub, the tests suspend the GitHub mock.
  """

  use BorsNG.ConnCase

  alias BorsNG.Command
  alias BorsNG.Database.Attempt
  alias BorsNG.Database.Batch
  alias BorsNG.Database.Context.Permission
  alias BorsNG.Database.Installation
  alias BorsNG.Database.LinkMemberProject
  alias BorsNG.Database.LinkPatchBatch
  alias BorsNG.Database.LinkUserProject
  alias BorsNG.Database.Patch
  alias BorsNG.Database.Project
  alias BorsNG.Database.Repo
  alias BorsNG.Database.User
  alias BorsNG.Database.UserPatchDelegation
  alias BorsNG.GitHub
  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Message
  alias BorsNG.Worker.Syncer
  alias BorsNG.WebhookController

  @inst 98
  @repo 28
  @conn {{:installation, @inst}, @repo}

  # The default branch's configuration: a delegate may change sources and docs.
  @restrict_toml ~s"""
  status = ["ci"]
  [delegation]
  restrict_to_paths = ["src/**", "docs/**"]
  """

  # The same, after its maintainers narrowed the list.
  @docs_only_toml ~s"""
  status = ["ci"]
  [delegation]
  restrict_to_paths = ["docs/**"]
  """

  # A configuration with no `[delegation]` table: what the staging and trying
  # merges have here, and what a branch cut before the table was added has.
  @build_toml ~s/status = ["ci"]\n/

  # The delegation is given at h0. h1 adds to src/; h2 adds a workflow, which
  # is outside the delegation's paths.
  @h0 "h0"
  @h1 "h1"
  @h2 "h2"
  @source "src/A.lean"
  @workflow ".github/workflows/ci.yml"

  setup do
    inst = Repo.insert!(%Installation{installation_xref: @inst})

    proj =
      Repo.insert!(%Project{
        installation_id: inst.id,
        repo_xref: @repo,
        name: "example/standing",
        staging_branch: "staging",
        trying_branch: "trying"
      })

    reviewer = Repo.insert!(%User{user_xref: 101, login: "reviewer"})
    member = Repo.insert!(%User{user_xref: 102, login: "member"})
    author = Repo.insert!(%User{user_xref: 103, login: "pr_author"})
    other = Repo.insert!(%User{user_xref: 104, login: "other"})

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

    GitHub.ServerMock.put_state(%{
      @conn => %{
        branches: %{
          "master" => "ini",
          "old" => "old0",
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
          "old" => %{"bors.toml" => @build_toml},
          "staging.tmp" => %{"bors.toml" => @build_toml},
          "trying.tmp" => %{"bors.toml" => @build_toml}
        },
        # The pull request's own file list, and what changed between commits.
        pr_files: %{1 => [@source, @workflow]},
        compare: %{
          {@h0, @h1} => [@source],
          {@h0, @h2} => [@source, @workflow]
        },
        compare_error: false,
        pulls: %{1 => pr()},
        pr_commits: %{
          1 => [%GitHub.Commit{sha: @h1, author_name: "a", author_email: "e"}]
        }
      }
    })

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

    {:ok,
     proj: proj, patch: patch, reviewer: reviewer, member: member, author: author, other: other}
  end

  defp update_mock(fun) do
    state = GitHub.ServerMock.get_state()
    GitHub.ServerMock.put_state(Map.update!(state, @conn, fun))
  end

  defp mock, do: Map.fetch!(GitHub.ServerMock.get_state(), @conn)
  defp branch(name), do: mock().branches[name]
  defp comments, do: mock().comments[1]
  defp commented?(text), do: Enum.any?(comments(), &(&1 =~ text))

  defp pr(fields \\ []) do
    struct!(
      %GitHub.Pr{
        number: 1,
        title: "T",
        body: "B",
        state: :open,
        base_ref: "master",
        head_sha: @h1,
        head_ref: "feature",
        base_repo_id: @repo,
        head_repo_id: @repo,
        user: %GitHub.User{id: 103, login: "pr_author"},
        merged: false,
        draft: false
      },
      fields
    )
  end

  defp delegate!(user, patch) do
    Permission.delegate(user, patch,
      expires_at:
        NaiveDateTime.utc_now()
        |> NaiveDateTime.add(86_400, :second)
        |> NaiveDateTime.truncate(:second),
      delegated_at_commit: @h0
    )
  end

  # -- webhooks --------------------------------------------------------------

  # A `pull_request` event, after GitHub's own view of the pull request has
  # changed the same way: `fields` are those of `GitHub.Pr`.
  defp pr_event(action, fields \\ [], extra \\ %{}) do
    pr = pr(fields)
    update_mock(&put_in(&1, [:pulls, 1], pr))

    body =
      Map.merge(extra, %{
        "repository" => %{"id" => @repo},
        "action" => action,
        "pull_request" => %{
          "number" => 1,
          "title" => "T",
          "body" => "B",
          "state" => Atom.to_string(pr.state),
          "draft" => pr.draft,
          "base" => %{"ref" => pr.base_ref, "repo" => %{"id" => @repo}},
          "head" => %{"sha" => pr.head_sha, "ref" => "feature", "repo" => %{"id" => @repo}},
          "merged_at" => nil,
          "mergeable" => true,
          "user" => %{"id" => 103, "login" => "pr_author", "avatar_url" => "U"}
        }
      })

    handled("pull_request", body)
  end

  # The author changes the pull request's base, as GitHub's "Edit" allows.
  defp retarget(base, fields \\ []) do
    pr_event("edited", [base_ref: base] ++ fields, %{
      "changes" => %{"base" => %{"ref" => %{"from" => "master"}}}
    })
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

  # A comment's handler is inside the delegation gate, which waits on the
  # held mock.
  defp gate_waiting? do
    BorsNG.WebhookController.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.any?(fn pid ->
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, stack} ->
          Enum.any?(stack, &match?({BorsNG.Worker.DelegationInvalidator, _, _, _}, &1))

        nil ->
          false
      end
    end)
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("waited too long")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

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

  # Runs `start`, and holds GitHub when it is asked for `branch`'s
  # `bors.toml`. Runs `meanwhile` there, then lets GitHub answer.
  defp at_toml_read(proj, branch, start, meanwhile) do
    test = self()
    github = Process.whereis(BorsNG.GitHub)

    hook = fn
      :waiting, {:in, {:"$gen_call", _, {:get_file, _, {^branch, "bors.toml"}}}}, _ ->
        send(test, :held)

        receive do
          :go -> :done
        end

      state, _, _ ->
        state
    end

    :sys.install(github, {hook, :waiting})

    try do
      start.()
      assert_receive :held, 5_000
      meanwhile.()
      send(github, :go)
      settle(proj)
    after
      :sys.remove(github, hook)
    end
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

  # Starts the waiting batch, then reports CI's result for the staging commit.
  defp build(proj, ci) do
    poll_batcher(proj)
    staged = branch("staging")
    update_mock(&put_in(&1, [:statuses, staged], %{"ci" => ci}))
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

  # -- a retry, when the approval's giver could not give it now ----------------

  # The reply to a retry of an approval that `login` gave and could not give
  # now.
  defp refused_for(login), do: Message.generate_message({:retry_refused, :approver, login})

  describe "a retry after a failed build, of an approval whose giver could not give it now" do
    test "a delegate's, after `bors d-`: a member's retry does not queue it",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()
      # Nothing stands, so the reviewer is told of no approval to retract.
      refute commented?("still counts")

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert refused_for("pr_author") in comments()
    end

    test "a delegate's, after `bors d-=`: the other delegate's retry does not queue it",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer, other: other} do
      delegate!(delegate, patch)
      delegate!(other, patch)
      approve_and_fail(proj, patch, delegate)

      say(reviewer, "bors d-=pr_author")
      settle(proj)
      assert [%{user_id: left}] = delegations()
      assert left == other.id

      say(other, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert refused_for("pr_author") in comments()

      # The delegate who is left approves for themselves, through the gate.
      say(other, "bors r+")
      settle(proj)
      assert %{reviewer: "other"} = queued_link(patch)
    end

    test "a delegate's, after the delegation expired: a member's retry does not queue it",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      past = NaiveDateTime.utc_now() |> NaiveDateTime.add(-60, :second)

      Repo.update_all(UserPatchDelegation,
        set: [expires_at: NaiveDateTime.truncate(past, :second)]
      )

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert refused_for("pr_author") in comments()
    end

    test "a delegate's, after the pull request was a draft: a member's retry does not queue it",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      pr_event("converted_to_draft", draft: true)
      settle(proj)
      assert [] == delegations()
      pr_event("ready_for_review")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      # The draft ended the approval itself, as `bors r-` does
      # (approval_end_test.exs), so there is nothing to repeat.
      assert "Nothing to retry: this pull request was made a draft after the last approval." in comments()
    end

    test "a delegate's, after the pull request was closed and reopened: a member's retry does not queue it",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      pr_event("closed", state: :closed)
      settle(proj)
      assert [] == delegations()
      pr_event("reopened")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      # The close ended the approval itself, as `bors r-` does
      # (approval_end_test.exs), so there is nothing to repeat.
      assert "Nothing to retry: this pull request was closed after the last approval." in comments()
    end

    test "a reviewer's, taken off the project since: a member's retry does not queue it",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      Repo.delete_all(LinkUserProject)

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert refused_for("reviewer") in comments()
    end

    # The gate that the delegate's `bors r+` met is asked again, about the
    # delegate.
    test "a delegate's, after the base's paths were narrowed to leave the change out: a retry revokes and does not queue it",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      update_mock(&put_in(&1, [:files, "master", "bors.toml"], @docs_only_toml))

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert [] == delegations()
      assert commented?("Delegation for @pr_author revoked")
      assert refused_for("pr_author") in comments()
    end

    test "a delegate's, when the change cannot be read from GitHub: a retry is refused and the delegation kept",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      update_mock(&Map.put(&1, :compare_error, true))

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert [_] = delegations()
      assert commented?("Couldn't repeat an approval given via delegation")
      refute refused_for("pr_author") in comments()

      # Asking again re-runs the gate.
      update_mock(&Map.put(&1, :compare_error, false))
      say(member, "bors retry")
      settle(proj)
      assert %{reviewer: "pr_author"} = queued_link(patch)
    end

    test "a delegate's, when the base's bors.toml cannot be read: a retry is refused and the delegation kept",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      update_mock(&put_in(&1, [:files, "master", "bors.toml"], :error))

      say(member, "bors retry")
      settle(proj)

      assert nil == queued_link(patch)
      assert [_] = delegations()
      assert commented?("Couldn't repeat an approval given via delegation: bors could not read")
    end

    # The ordinary uses, which stay.
    test "a delegate's, with the delegation in place: a member's retry queues it",
         %{proj: proj, patch: patch, author: delegate, member: member} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      say(member, "bors retry")
      settle(proj)

      assert %{reviewer: "pr_author", patch: %{commit: @h1}} = queued_link(patch)
      assert [_] = delegations()
    end

    test "a delegate's own retry, with the delegation in place, queues it",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      approve_and_fail(proj, patch, delegate)

      say(delegate, "bors retry")
      settle(proj)

      assert %{reviewer: "pr_author"} = queued_link(patch)
    end

    test "a reviewer's: a member's retry queues it, with no call to the gate",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)

      # A gate that asked GitHub would be refused by this.
      update_mock(&Map.put(&1, :compare_error, true))
      update_mock(&put_in(&1, [:files, "master", "bors.toml"], :error))

      say(member, "bors retry")
      settle(proj)

      assert %{reviewer: "reviewer", patch: %{commit: @h1}} = queued_link(patch)
    end

    test "the reply cannot be parsed as a command" do
      assert [] == Command.parse(refused_for("pr_author"))
    end
  end

  # -- `bors r+`, when the delegation goes while the gate asks GitHub ----------

  describe "a delegate's r+" do
    test "is denied when the delegation was removed while the gate asked GitHub",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      hold_github()
      say(delegate, "bors r+")
      wait_until(&gate_waiting?/0)
      Repo.delete_all(UserPatchDelegation)
      release_github()
      settle(proj)

      assert nil == queued_link(patch)
      assert commented?("Permission denied")
    end

    test "is queued when the delegation holds while the gate asks GitHub",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      hold_github()
      say(delegate, "bors r+")
      wait_until(&gate_waiting?/0)
      release_github()
      settle(proj)

      assert %{reviewer: "pr_author", patch: %{commit: @h1}} = queued_link(patch)
      refute commented?("Permission denied")
    end
  end

  # -- the pull request's base -------------------------------------------------

  # A delegation's paths are read from the `bors.toml` of the pull request's
  # base branch, and the pull request's author can change its base. A change
  # of base ends the delegation.
  describe "a delegate who changes the pull request's base to a branch with no path list" do
    test "loses the delegation, and is told",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      retarget("old")
      settle(proj)

      assert [] == delegations()
      assert Repo.get!(Patch, patch.id).into_branch == "old"
      assert WebhookController.base_changed_message("master", "old") in comments()
    end

    test "has no try of a head out of the paths",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      retarget("old")
      pr_event("synchronize", base_ref: "old", head_sha: @h2)
      settle(proj)

      say(delegate, "bors try")
      settle(proj)

      assert [] == attempts(patch)
      assert branch("trying") == ""
      assert commented?("Permission denied")
    end

    test "has no r+ of a head out of the paths",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      retarget("old")
      pr_event("synchronize", base_ref: "old", head_sha: @h2)
      settle(proj)

      say(delegate, "bors r+")
      settle(proj)

      assert nil == queued_link(patch)
      assert branch("staging") == ""
      assert commented?("Permission denied")
    end

    test "does not have it back by changing the base back",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      retarget("old")
      settle(proj)

      pr_event("edited", [head_sha: @h2], %{
        "changes" => %{"base" => %{"ref" => %{"from" => "old"}}}
      })

      settle(proj)

      assert [] == delegations()
      assert Repo.get!(Patch, patch.id).into_branch == "master"
    end

    # The control: on the base the delegation was given for, the push revokes.
    test "and who does not change it loses the delegation by the same push",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      pr_event("synchronize", head_sha: @h2)
      settle(proj)

      assert [] == delegations()

      say(delegate, "bors try")
      settle(proj)

      assert branch("trying") == ""
      assert commented?("Permission denied")
    end
  end

  describe "a pull request's delegations" do
    test "end with any sync that finds another base, not only a webhook's",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      Syncer.sync_patch(proj.id, pr(base_ref: "old"))

      assert [] == delegations()
      assert Repo.get!(Patch, patch.id).into_branch == "old"
    end

    # bors records its own retargets (of a bundle's members) before the
    # `edited` event that echoes them arrives.
    test "stay through a change of base that bors made and recorded",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      Repo.update!(Patch.changeset(patch, %{into_branch: "old", retargeted_from: "master"}))

      retarget("old")
      settle(proj)

      assert [_] = delegations()
      assert Repo.get!(Patch, patch.id).retargeted_from == "master"
      refute commented?("base changed")
    end

    test "stay through an edit that leaves the base alone",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)

      pr_event("edited", [], %{"changes" => %{"title" => %{"from" => "S"}}})
      settle(proj)

      assert [_] = delegations()
      assert [] == comments()
    end

    test "end silently when none is left to tell of",
         %{proj: proj, patch: patch} do
      retarget("old")
      settle(proj)

      assert Repo.get!(Patch, patch.id).into_branch == "old"
      assert [] == comments()
    end

    # `bors d+` reads the base's `bors.toml` before it delegates: a change of
    # base that lands meanwhile is not followed by a delegation on the new
    # base.
    test "do not begin on the new base when it is changed while `bors d+` reads the old one's",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      at_toml_read(proj, "master", fn -> say(reviewer, "bors d+ for=24h") end, fn ->
        Syncer.sync_patch(proj.id, pr(base_ref: "old"))
      end)

      assert [] == delegations()
      assert Repo.get!(Patch, patch.id).into_branch == "old"
      refute commented?("can now approve")
      assert WebhookController.base_changed_message("master", "old") in comments()
    end

    test "the reply to a change of base cannot be parsed as a command" do
      assert [] == Command.parse(WebhookController.base_changed_message("master", "old"))
    end
  end
end
