defmodule BorsNG.ApprovedHeadTest do
  @moduledoc """
  The head that an approval queues, when the pull request is pushed to after
  the approval was given or checked.

  Two places come between the command and the queue: the wait before
  queueing (the prerun poll), and the `r+` gate, which checks the head the
  command read and calls GitHub before the batcher is asked.

  Events arrive as webhooks, as in `BorsNG.DelegateTryRetryTest`, whose
  helpers these follow. The prerun poll is a timer of a minute: the tests
  send the message it would send, which carries the patch as it was when the
  wait began.
  """

  use BorsNG.ConnCase

  alias BorsNG.Command
  alias BorsNG.Database.Attempt
  alias BorsNG.Database.Batch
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

  @inst 98
  @repo 28
  @conn {{:installation, @inst}, @repo}

  # The base branch's configuration, as a large project might have it in the
  # parts that matter here: block labels, `[dependencies]`, a delegation
  # restricted to sources and docs, and no `pr_status`.
  @base_toml ~s"""
  status = ["ci"]
  block_labels = ["blocked"]

  [dependencies]
  keywords = ["- [ ] depends on:"]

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

  # h1 changes only src/; h2 adds a workflow, outside the delegation's paths.
  @h1 "h1"
  @h2 "h2"
  @workflow ".github/workflows/ci.yml"

  @waiting Message.generate_message({:preflight, :waiting})
  @duplicate Message.generate_message({:preflight, :duplicate})
  @timeout Message.generate_message({:preflight, :timeout})
  @head_moved Message.generate_message(:approval_head_moved)

  setup do
    inst = Repo.insert!(%Installation{installation_xref: @inst})

    proj =
      Repo.insert!(%Project{
        installation_id: inst.id,
        repo_xref: @repo,
        name: "example/approved",
        staging_branch: "staging",
        trying_branch: "trying"
      })

    reviewer = Repo.insert!(%User{user_xref: 201, login: "reviewer"})
    member = Repo.insert!(%User{user_xref: 202, login: "member"})
    author = Repo.insert!(%User{user_xref: 203, login: "pr_author"})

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

    # By default h1's own bors.toml makes the preflight wait, and h2's does
    # not.
    put_mock(h1: @waiting_toml, h2: @build_toml)

    reply_timeout = Application.get_env(:bors, :webhook_reply_timeout_ms)
    Application.put_env(:bors, :webhook_reply_timeout_ms, 50)

    on_exit(fn ->
      if pid = Process.whereis(BorsNG.GitHub), do: :sys.resume(pid)

      if reply_timeout,
        do: Application.put_env(:bors, :webhook_reply_timeout_ms, reply_timeout),
        else: Application.delete_env(:bors, :webhook_reply_timeout_ms)
    end)

    {:ok, proj: proj, patch: patch, reviewer: reviewer, member: member, author: author}
  end

  # `:base`, `:h1` and `:h2` are the bors.toml at each ref (`:error` for a
  # read that fails); other options are the mock's error knobs.
  defp put_mock(opts) do
    {tomls, knobs} = Keyword.split(opts, [:base, :h1, :h2])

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
            comments: %{1 => []},
            statuses: %{},
            labels: %{1 => []},
            files: %{
              "master" => %{"bors.toml" => Keyword.get(tomls, :base, @base_toml)},
              @h1 => %{"bors.toml" => Keyword.get(tomls, :h1, @base_toml)},
              @h2 => %{"bors.toml" => Keyword.get(tomls, :h2, @base_toml)},
              "staging.tmp" => %{"bors.toml" => @build_toml},
              "trying.tmp" => %{"bors.toml" => @build_toml}
            },
            pr_files: %{1 => ["src/A.lean", @workflow]},
            compare: %{{@h1, @h2} => [@workflow]},
            pulls: %{1 => pr(@h1)},
            pr_commits: %{
              1 => [%GitHub.Commit{sha: @h2, author_name: "a", author_email: "e"}]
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

  defp live_head(head), do: update_mock(&put_in(&1, [:pulls, 1], pr(head)))
  defp set_status(commit, statuses), do: update_mock(&put_in(&1, [:statuses, commit], statuses))

  defp mock, do: Map.fetch!(GitHub.ServerMock.get_state(), @conn)
  defp branch(name), do: mock().branches[name]
  defp comments, do: mock().comments[1]
  defp commented?(text), do: Enum.any?(comments(), &(&1 =~ text))
  defp count(text), do: Enum.count(comments(), &(&1 == text))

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
      user: %GitHub.User{id: 203, login: "pr_author"},
      merged: false,
      draft: false
    }
  end

  defp delegate!(user, patch) do
    Repo.insert!(%UserPatchDelegation{
      user_id: user.id,
      patch_id: patch.id,
      expires_at:
        NaiveDateTime.utc_now()
        |> NaiveDateTime.add(86_400, :second)
        |> NaiveDateTime.truncate(:second),
      delegated_at_commit: @h1
    })
  end

  defp delegations, do: Repo.all(UserPatchDelegation)

  # -- webhooks --------------------------------------------------------------

  defp pr_event(action, head, state \\ "open") do
    body = %{
      "repository" => %{"id" => @repo},
      "action" => action,
      "pull_request" => pr_event_body(head, state)
    }

    handled("pull_request", body)
  end

  defp pr_event_body(head, state) do
    %{
      "number" => 1,
      "title" => "T",
      "body" => "B",
      "state" => state,
      "draft" => false,
      "base" => %{"ref" => "master", "repo" => %{"id" => @repo}},
      "head" => %{"sha" => head, "ref" => "feature", "repo" => %{"id" => @repo}},
      "merged_at" => nil,
      "mergeable" => true,
      "user" => %{"id" => 203, "login" => "pr_author", "avatar_url" => "U"}
    }
  end

  defp push(head), do: pr_event("synchronize", head)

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

  # A process under `supervisor` is waiting in `module`, on the held mock.
  defp waiting_in?(supervisor, module) do
    supervisor
    |> Task.Supervisor.children()
    |> Enum.any?(fn pid ->
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, stack} -> Enum.any?(stack, &match?({^module, _, _, _}, &1))
        nil -> false
      end
    end)
  end

  # A comment's handler is in the delegation gate, waiting on the held mock.
  defp gate_waiting? do
    waiting_in?(BorsNG.WebhookController.TaskSupervisor, BorsNG.Worker.DelegationInvalidator)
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

  defp sync_with(pid) do
    :sys.get_state(pid, 10_000)
  catch
    :exit, {:normal, _} -> :ok
    :exit, {:noproc, _} -> :ok
  end

  # What the timer set when the wait began sends: the approval (the name it
  # is given under, and no giver) and the patch as the batcher had it then.
  defp fire_poll(proj, reviewer, armed, try_num \\ 1) do
    pid = batcher(proj)
    send(pid, {:prerun_poll, try_num, {{reviewer, nil}, armed, nil}})
    settle(proj)
  end

  # Whether the batcher sets the timer for another prerun poll while `fun`
  # runs: whether the wait goes on.
  defp arms_poll?(proj, fun) do
    pid = batcher(proj)
    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [:global])
    :erlang.trace(pid, true, [:call])

    try do
      fun.()

      receive do
        {:trace, ^pid, :call, {:erlang, :send_after, [_, _, {:prerun_poll, _, _} | _]}} -> true
      after
        200 -> false
      end
    after
      :erlang.trace(pid, false, [:call])
      :erlang.trace_pattern({:erlang, :send_after, :_}, false, [:global])
    end
  end

  # The patch as the batcher read it when the wait began.
  defp armed(patch), do: Repo.get!(Patch, patch.id)

  defp poll_batcher(proj) do
    Repo.update_all(Batch, set: [last_polled: 0])
    pid = batcher(proj)
    send(pid, {:poll, :once})
    sync_with(pid)
  end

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

  defp attempts(patch), do: Repo.all(Attempt.all_for_patch(patch.id, :incomplete))

  # Starts the waiting batch, then reports CI's result for the staging commit.
  defp build(proj, ci) do
    poll_batcher(proj)
    staged = branch("staging")
    set_status(staged, %{"ci" => ci})
    poll_batcher(proj)
    staged
  end

  defp approve_and_wait(proj, patch, approver) do
    say(approver, "bors r+")
    settle(proj)
    assert nil == queued_link(patch)
    assert @waiting in comments()
    armed(patch)
  end

  # -- the wait before queueing -----------------------------------------------

  describe "the wait before queueing" do
    test "(a) a wait that h1's own bors.toml asks for: a push of h2 ends it, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)
      assert armed.commit == @h1

      live_head(@h2)
      push(@h2)
      settle(proj)
      assert nil == queued_link(patch)

      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)

      assert nil == queued_link(patch)
      assert @head_moved in comments()
      poll_batcher(proj)
      assert branch("master") == "ini"
    end

    test "(a) a wait from a failed read, with no pr_status anywhere: a push of h2 ends it",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      # Neither the base's nor the heads' bors.toml has a pr_status, as in
      # the configuration above, and the preflight's first read fails once.
      put_mock(h1: @base_toml, h2: @base_toml, get_labels_error: 1)

      armed = approve_and_wait(proj, patch, reviewer)

      live_head(@h2)
      push(@h2)
      settle(proj)

      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)

      assert nil == queued_link(patch)
      assert @head_moved in comments()
    end

    test "(b) an r- during the wait ends it, and nothing is queued once the status passes",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      say(reviewer, "bors r-")
      settle(proj)
      assert nil == queued_link(patch)

      set_status(@h1, %{"pr-ci" => :ok})
      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)

      assert nil == queued_link(patch)
      refute @head_moved in comments()
    end

    test "(b) an r- and a push during the wait end it",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      say(reviewer, "bors r-")
      settle(proj)

      live_head(@h2)
      push(@h2)
      settle(proj)

      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)

      assert nil == queued_link(patch)
      poll_batcher(proj)
      assert branch("master") == "ini"
    end

    test "(c) a delegate's r+ inside the paths waits; a push of h2 outside them ends the wait, and nothing is queued",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      armed = approve_and_wait(proj, patch, delegate)

      live_head(@h2)
      push(@h2)
      settle(proj)

      # The push-path invalidator ran to its end.
      assert [] == delegations()
      assert commented?("Delegation for @pr_author revoked")

      refute arms_poll?(proj, fn -> fire_poll(proj, "pr_author", armed) end)

      assert nil == queued_link(patch)
      assert @head_moved in comments()
      poll_batcher(proj)
      assert branch("master") == "ini"
    end

    test "after a push, an r+ of h2 waits on its own, and its wait queues h2",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(h1: @waiting_toml, h2: @waiting_toml)
      armed_h1 = approve_and_wait(proj, patch, reviewer)

      live_head(@h2)
      push(@h2)
      settle(proj)

      say(reviewer, "bors r+")
      settle(proj)
      armed_h2 = armed(patch)
      assert armed_h2.commit == @h2

      # The wait for h1 ends without a word: the reviewer has approved again.
      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed_h1) end)
      refute @head_moved in comments()

      set_status(@h2, %{"pr-ci" => :ok})
      fire_poll(proj, "reviewer", armed_h2)

      assert %{reviewer: "reviewer", patch: %{commit: @h2}} = queued_link(patch)
    end

    # The ordinary use of the wait.
    test "an r+ given while CI runs, with no push, is queued when CI passes",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      assert arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)
      assert nil == queued_link(patch)

      set_status(@h1, %{"pr-ci" => :ok})
      fire_poll(proj, "reviewer", armed, 2)

      assert %{reviewer: "reviewer", patch: %{commit: @h1}} = queued_link(patch)
      assert build(proj, :ok) == "ini" <> @h1
      assert branch("master") == "ini" <> @h1
    end
  end

  describe "what ends the wait" do
    test "a push does, even while h2 would wait too",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(h1: @waiting_toml, h2: @waiting_toml)
      armed = approve_and_wait(proj, patch, reviewer)

      live_head(@h2)
      push(@h2)
      settle(proj)

      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)
      assert nil == queued_link(patch)
      assert @head_moved in comments()
    end

    test "closing the pull request does, with the message for a duplicate request",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      pr_event("closed", @h1, "closed")
      settle(proj)

      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed) end)
      assert nil == queued_link(patch)
      assert @duplicate in comments()
    end

    test "a second r+ does not: it starts a second wait, and the later poll finds the patch queued",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      armed = approve_and_wait(proj, patch, reviewer)
      Repo.insert!(%LinkUserProject{user_id: member.id, project_id: proj.id})
      say(member, "bors r+")
      settle(proj)
      assert 2 == count(@waiting)

      set_status(@h1, %{"pr-ci" => :ok})
      fire_poll(proj, "reviewer", armed)
      assert %{reviewer: "reviewer"} = queued_link(patch)

      fire_poll(proj, "member", armed)
      assert @duplicate in comments()
    end

    test "the timeout does", %{proj: proj, patch: patch, reviewer: reviewer} do
      armed = approve_and_wait(proj, patch, reviewer)

      # Thirty-one polls of a minute each, past the default of thirty minutes.
      refute arms_poll?(proj, fn -> fire_poll(proj, "reviewer", armed, 31) end)
      assert @timeout in comments()
      assert nil == queued_link(patch)
    end

    test "the batcher stopping does: a periodic poll with no batch stops it, timer and all",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      approve_and_wait(proj, patch, reviewer)

      pid = batcher(proj)
      ref = Process.monitor(pid)
      send(pid, {:poll, :once})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    end
  end

  # -- the r+ gate --------------------------------------------------------------

  describe "a delegate's r+ and the gate" do
    test "(a) a push during the gate's call to GitHub: the gate passes h1, and h2 is not queued",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)
      live_head(@h2)

      hold_github()
      say(delegate, "bors r+")
      # The command read h1, and its gate waits on GitHub.
      assert gate_waiting?()

      push(@h2)
      release_github()
      settle(proj)

      assert nil == queued_link(patch)
      assert @head_moved in comments()

      # The push revoked the delegation, and there is no approval to stand.
      assert [] == delegations()
      assert commented?("Delegation for @pr_author revoked")

      poll_batcher(proj)
      assert branch("staging") == ""
      assert branch("master") == "ini"
    end

    test "(a) the command given the patch at h1 while the row has h2: nothing is queued",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)
      live_head(@h2)
      seen = patch
      Repo.update!(Patch.changeset(patch, %{commit: @h2}))

      Command.run(%Command{
        project: proj,
        commenter: delegate,
        comment: "bors r+",
        pr_xref: 1,
        patch: seen,
        is_draft: false
      })

      settle(proj)

      assert nil == queued_link(patch)
      assert @head_moved in comments()
      # The gate compared h1 with h1, and revoked nothing.
      assert [_] = delegations()
    end

    test "a reviewer's r+ given at h1 and handled after a push of h2 is not queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(h1: @build_toml, h2: @build_toml)
      seen = patch
      Repo.update!(Patch.changeset(patch, %{commit: @h2}))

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
      assert @head_moved in comments()
    end

    test "(b) the base's bors.toml cannot be read: the r+ of h2, outside the paths, is refused",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(base: :error, h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)

      # The push-path invalidator cannot read it either, and fails open, as
      # it is meant to.
      live_head(@h2)
      push(@h2)
      settle(proj)
      assert [_] = delegations()

      say(delegate, "bors r+")
      settle(proj)

      assert nil == queued_link(patch)

      assert commented?(
               "Couldn't approve via delegation: bors could not read a valid `bors.toml`"
             )

      # Kept: asking again re-runs the gate.
      assert [_] = delegations()
    end

    test "(b) the base's bors.toml cannot be read: a try of h2, outside the paths, is refused",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(base: :error, h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)

      live_head(@h2)
      push(@h2)
      settle(proj)

      say(delegate, "bors try")
      settle(proj)

      assert branch("trying") == ""
      assert [] == attempts(patch)
      assert commented?("Couldn't start a try via delegation: bors could not read a valid")
    end

    test "(b) once the base's bors.toml can be read again, the r+ is checked and revokes",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(base: :error, h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)

      live_head(@h2)
      push(@h2)
      settle(proj)

      update_mock(&put_in(&1, [:files, "master", "bors.toml"], @base_toml))
      say(delegate, "bors r+")
      settle(proj)

      assert nil == queued_link(patch)
      assert [] == delegations()
      assert commented?("Delegation for @pr_author revoked")
    end

    test "a base branch with no bors.toml at all does not restrict a delegation",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(base: nil, h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)

      live_head(@h2)
      push(@h2)
      settle(proj)

      say(delegate, "bors r+")
      settle(proj)

      assert %{reviewer: "pr_author", patch: %{commit: @h2}} = queued_link(patch)
    end

    test "a base bors.toml that does not parse refuses a delegate's r+",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(base: "status = [", h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)

      say(delegate, "bors r+")
      settle(proj)

      assert nil == queued_link(patch)

      assert commented?(
               "Couldn't approve via delegation: bors could not read a valid `bors.toml`"
             )
    end

    test "a reviewer's r+ does not read the base's bors.toml",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(base: :error, h1: @build_toml, h2: @build_toml)

      say(reviewer, "bors r+")
      settle(proj)

      assert %{reviewer: "reviewer"} = queued_link(patch)
    end
  end

  test "the new replies cannot be parsed as commands" do
    for msg <- [@head_moved] do
      assert [] == Command.parse(msg), msg
    end
  end

  describe "a head that moves without a push" do
    test "an edited event carrying h2 is handled as a push: the queued patch is cancelled",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(h1: @build_toml, h2: @build_toml)
      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer"} = queued_link(patch)

      live_head(@h2)
      pr_event("edited", @h2)
      settle(proj)

      assert nil == queued_link(patch)
      assert Message.generate_message({:canceled, :failed, :push}) in comments()
      poll_batcher(proj)
      assert branch("staging") == ""
      assert branch("master") == "ini"
    end

    test "an edited event at the same head leaves the queue alone",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(h1: @build_toml, h2: @build_toml)
      say(reviewer, "bors r+")
      settle(proj)

      pr_event("edited", @h1)
      settle(proj)

      assert %{reviewer: "reviewer", patch: %{commit: @h1}} = queued_link(patch)
      assert build(proj, :ok) == "ini" <> @h1
    end

    test "an edited event carrying h2 re-checks a delegation, as a push does",
         %{proj: proj, patch: patch, author: delegate} do
      put_mock(h1: @build_toml, h2: @build_toml)
      delegate!(delegate, patch)

      live_head(@h2)
      pr_event("edited", @h2)
      settle(proj)

      assert [] == delegations()
      assert commented?("Delegation for @pr_author revoked")
    end

    test "a review event carrying h2 is handled as a push",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      put_mock(h1: @build_toml, h2: @build_toml)
      say(reviewer, "bors r+")
      settle(proj)
      assert %{} = queued_link(patch)

      live_head(@h2)

      body = %{
        "repository" => %{"id" => @repo},
        "action" => "submitted",
        "review" => %{
          "body" => "Looks fine.",
          "user" => %{"id" => member.user_xref, "login" => member.login, "avatar_url" => "U"}
        },
        "pull_request" => pr_event_body(@h2, "open")
      }

      handled("pull_request_review", body)
      settle(proj)

      assert nil == queued_link(patch)
      assert Repo.get!(Patch, patch.id).commit == @h2
    end
  end

  describe "the preflight and a delegation's expiry" do
    test "stamps a forever-delegation from the base's bors.toml, not the head's",
         %{proj: proj, patch: patch, reviewer: reviewer, author: author} do
      # The base's default is a day; the head asks for the most bors allows.
      ninety_days = 90 * 86_400

      put_mock(
        base: @base_toml <> "default_expiry_sec = 86400\n",
        h1: @build_toml <> "[delegation]\ndefault_expiry_sec = #{ninety_days}\n"
      )

      Repo.insert!(%UserPatchDelegation{
        user_id: author.id,
        patch_id: patch.id,
        delegated_at_commit: @h1
      })

      say(reviewer, "bors r+")
      settle(proj)

      [%{expires_at: expires_at}] = delegations()
      assert NaiveDateTime.diff(expires_at, NaiveDateTime.utc_now()) in 86_000..86_400
    end
  end
end
