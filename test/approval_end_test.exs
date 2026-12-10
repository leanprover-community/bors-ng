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
  alias BorsNG.Command
  alias BorsNG.Database.Context.Delegation
  alias BorsNG.Database.Context.Permission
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
  alias BorsNG.Database.UserPatchDelegation
  alias BorsNG.GitHub
  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Message
  alias BorsNG.Worker.Syncer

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

  # The same, with a label that keeps the pull request out of the queue.
  @blocking_toml ~s"""
  status = ["ci"]
  pr_status = ["pr-ci"]
  block_labels = ["blocked"]
  """

  @build_toml ~s/status = ["ci"]\n/

  # Pull request #1 is at h1, delegated at h0; #2 is at g1.
  @h0 "h0"
  @h1 "h1"
  @g1 "g1"
  @source "src/A.lean"

  @waiting Message.generate_message({:preflight, :waiting})
  @duplicate Message.generate_message({:preflight, :duplicate})
  @blocked Message.generate_message({:preflight, :blocked_labels})
  @failed_status Message.generate_message({:preflight, :pr_status})
  @closed_since Message.generate_message(
                  {:nothing_to_retry, {:approval_ended, :closed}, nil, :approval}
                )
  @draft_since Message.generate_message(
                 {:nothing_to_retry, {:approval_ended, :draft}, nil, :approval}
               )
  @bundle_waiting Message.generate_message({:bundle_waiting, [2]})
  @bundle_waiting_for_1 Message.generate_message({:bundle_waiting, [1]})
  @last_unapproved Message.generate_message({:bundle_last_unapproved, :awaiting_review})
  @giver_gone Message.generate_message({:approval_giver_gone, "pr_author"})
  @base_changed Message.generate_message({:approval_base_changed, "master"})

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
  defp set_labels(labels), do: update_mock(&put_in(&1, [:labels, 1], labels))

  defp mock, do: Map.fetch!(GitHub.ServerMock.get_state(), @conn)
  defp branch(name), do: mock().branches[name]
  defp comments(number \\ 1), do: mock().comments[number]
  defp commented?(text, number \\ 1), do: Enum.any?(comments(number), &(&1 =~ text))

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

  defp delegate!(user, patch, expires_in \\ 86_400) do
    Repo.insert!(%UserPatchDelegation{
      user_id: user.id,
      patch_id: patch.id,
      expires_at:
        NaiveDateTime.utc_now()
        |> NaiveDateTime.add(expires_in, :second)
        |> NaiveDateTime.truncate(:second),
      delegated_at_commit: @h0
    })
  end

  defp delegations, do: Repo.all(UserPatchDelegation)

  defp expire_delegations do
    past = NaiveDateTime.utc_now() |> NaiveDateTime.add(-60, :second)
    Repo.update_all(UserPatchDelegation, set: [expires_at: NaiveDateTime.truncate(past, :second)])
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

    handled("pull_request", body)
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

  # Runs `start`, and holds GitHub when the batcher asks it for #1's labels,
  # the first call of #1's preflight: in #1's own approval, at a poll of its
  # wait, or in the activation of its bundle by another member's approval,
  # by when the batcher has read the members. Runs `meanwhile` there, then
  # lets GitHub answer.
  defp at_preflight(proj, start, meanwhile) do
    test = self()
    github = Process.whereis(BorsNG.GitHub)

    hook = fn
      _, {:in, {:"$gen_call", _, {:get_labels, _, {1}}}}, _ ->
        send(test, :held)

        receive do
          :go -> :done
        end

      state, _, _ ->
        state
    end

    :sys.install(github, {hook, nil})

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

  # Runs `start`, which leads the batcher to queue the bundle, and stops the
  # batcher at its first query of the batches table after #1's preflight has
  # asked GitHub for #1's labels: once it has read the members to queue, and
  # before it links them to a batch. Runs `meanwhile` in a task of its own and
  # gives it a moment to finish, then lets the batcher go on. Returns what
  # `meanwhile` returned.
  defp at_bundle_queueing(proj, start, meanwhile) do
    test = self()
    github = Process.whereis(BorsNG.GitHub)
    batcher = batcher(proj)
    id = make_ref()
    event = :persistent_term.get(:db_repo).config()[:telemetry_prefix] ++ [:query]

    pause = fn _, _, metadata, _ ->
      if self() == batcher and metadata[:source] == "batches" do
        :telemetry.detach(id)
        send(test, :paused)

        receive do
          :go -> :ok
        end
      end
    end

    hook = fn
      :armed, {:in, {:"$gen_call", _, {:get_labels, _, {1}}}}, _ ->
        :ok = :telemetry.attach(id, event, pause, nil)
        :done

      state, _, _ ->
        state
    end

    :sys.install(github, {hook, :armed})

    try do
      start.()
      assert_receive :paused, 5_000
      task = Task.async(meanwhile)
      done = Task.yield(task, 300)
      send(batcher, :go)

      result =
        case done do
          {:ok, result} -> result
          nil -> Task.await(task, 5_000)
        end

      settle(proj)
      result
    after
      :sys.remove(github, hook)
      :telemetry.detach(id)
    end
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
  # `mock` is the mock to start from: by default, h1 asks for a PR status.
  defp approve_and_wait(proj, patch, approver, mock \\ [h1: @waiting_toml]) do
    put_mock(mock)
    poll = poll_set(proj, fn -> say(approver, "bors r+") && settle(proj) end)
    assert nil == queued_link(patch)
    assert @waiting in comments()
    assert {:prerun_poll, 1, _} = poll
    poll
  end

  # #1 and #2, which `author` opened, are a bundle: neither is queued until
  # both are approved. Returns them.
  defp bundle!(proj, patch, author) do
    bundle = Repo.insert!(PatchBundle.new(proj.id))
    second = insert_patch(proj, 2, @g1, author)

    for p <- [patch, second] do
      p |> Patch.changeset(%{bundle_id: bundle.id}) |> Repo.update!()
    end

    {Repo.get!(Patch, patch.id), Repo.get!(Patch, second.id)}
  end

  # `approver`'s `bors r+` on #1 is held for the bundle, which waits for #2.
  defp hold_for_bundle(proj, patch, approver) do
    say(approver, "bors r+")
    settle(proj)
    assert Repo.get!(Patch, patch.id).bundle_reviewer == approver.login
    assert nil == queued_link(patch)
    assert commented?(@bundle_waiting)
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
      assert @closed_since in comments()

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
      assert @draft_since in comments()

      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer", patch: %{commit: @h1}} = queued_link(patch)
    end

    # Without `use_squash_merge`, bors pushes a merge of the head to the base,
    # and GitHub reports the close as a merge.
    test "merged by bors with a merge commit: the close, a merge, logs nothing",
         %{proj: proj, reviewer: reviewer} do
      say(reviewer, "bors r+")
      settle(proj)
      assert build(proj, :ok) == "ini" <> @h1
      logged = Repo.all(Log)

      pr_event("closed", state: :closed, merged: true)
      settle(proj)

      assert logged == Repo.all(Log)
    end

    # With `use_squash_merge`, bors pushes a squash of the pull request to the
    # base and closes the pull request itself, so GitHub reports a close that
    # is not a merge. It is handled as one: the end of the approval is logged,
    # and the delegations end. The pull request is merged already.
    test "squash-merged by bors: the close, not a merge, logs the end of the approval and ends the delegations",
         %{proj: proj, patch: patch, reviewer: reviewer, author: author} do
      update_mock(fn repo ->
        repo
        |> put_in(
          [:files, "staging.tmp", "bors.toml"],
          @build_toml <> "use_squash_merge = true\n"
        )
        |> put_in([:branches, "staging-squash-merge.tmp"], "")
      end)

      delegate!(author, patch)
      say(reviewer, "bors r+")
      settle(proj)
      build(proj, :ok)

      # bors closed the pull request itself, and GitHub does not call it merged.
      assert %{state: :closed, merged: false} = mock().pulls[1]
      assert commented?("Pull request successfully merged into master")

      pr_event("closed", state: :closed)
      settle(proj)

      assert [{:approval_ended, :closed}] ==
               Log
               |> Repo.all()
               |> Enum.map(& &1.cmd)
               |> Enum.filter(&match?({:approval_ended, _}, &1))

      assert [] == delegations()
    end
  end

  # `bors retry` says what ended the last approval or try, when the walk of
  # the log stops at it.
  describe "a retry that finds nothing to repeat" do
    test "after `bors r-`: it says who said it",
         %{proj: proj, reviewer: reviewer, member: member, patch: patch} do
      approve_and_fail(proj, patch, reviewer)
      say(reviewer, "bors r-")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert "Nothing to retry: reviewer said `bors r-` after the last approval." in comments()
    end

    test "after `bors try-`: it says who said it",
         %{proj: proj, member: member} do
      say(member, "bors try")
      settle(proj)
      say(member, "bors try-")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert "Nothing to retry: member said `bors try-` after the last try." in comments()
    end

    test "after a `bors r-` with no approval or try before it: it says only that",
         %{proj: proj, reviewer: reviewer, member: member} do
      say(reviewer, "bors r-")
      settle(proj)

      say(member, "bors retry")
      settle(proj)

      assert "Nothing to retry." in comments()
    end

    test "the replies cannot be parsed as commands" do
      for ended_by <- [
            :deactivate,
            :try_cancel,
            {:approval_ended, :closed},
            {:approval_ended, :draft}
          ],
          login <- ["reviewer", nil],
          ended <- [:approval, :try] do
        reply = Message.generate_message({:nothing_to_retry, ended_by, login, ended})
        assert [] == Command.parse(reply), reply
      end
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

    assert "Nothing to retry: this pull request was closed after the last try." in comments()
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

  # -- B. an approval in no batch, whose giver may no longer approve -----------

  # An approval in no batch needs its giver's standing to enter one.
  describe "a delegate's r+ held for its bundle" do
    test "then `bors d-`: it is discarded, and the reply says so; #2 approved, the bundle waits for #1",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()

      assert commented?(
               "I discarded the approval pr_author gave under a removed delegation, which this PR held for its bundle. A reviewer can approve it with `bors r+`."
             )

      refute commented?("still counts")
      assert %{bundle_reviewer: nil, bundle_approver_id: nil} = Repo.get!(Patch, patch.id)

      say(reviewer, "bors r+", 2)
      settle(proj)

      assert nil == queued_link(patch)
      assert nil == queued_link(second)
      assert commented?(@last_unapproved)
      assert commented?(@bundle_waiting_for_1, 2)

      # A reviewer's approval of #1 queues the bundle.
      say(reviewer, "bors r+")
      settle(proj)
      assert %{reviewer: "reviewer"} = queued_link(patch)
      assert %{reviewer: "reviewer"} = queued_link(second)
    end

    test "then `bors d-=pr_author`: it is discarded, and the reply says so; #2 approved, the bundle waits for #1",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      say(reviewer, "bors d-=pr_author")
      settle(proj)
      assert [] == delegations()

      assert commented?(
               "I discarded the approval pr_author gave, which this PR held for its bundle. A reviewer can approve it with `bors r+`."
             )

      refute commented?("still counts")

      say(reviewer, "bors r+", 2)
      settle(proj)

      assert nil == queued_link(patch)
      assert nil == queued_link(second)
      assert commented?(@last_unapproved)
    end

    test "then the delegation expires, before the sweep; #2 approved: it is discarded when the bundle would queue, and bors says so",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      expire_delegations()

      say(reviewer, "bors r+", 2)
      settle(proj)

      assert nil == queued_link(patch)
      assert nil == queued_link(second)
      assert Message.generate_message({:held_approval_dropped, "pr_author"}) in comments()
      assert %{bundle_reviewer: nil} = Repo.get!(Patch, patch.id)
      assert commented?(@last_unapproved)
      assert commented?(@bundle_waiting_for_1, 2)
    end

    test "then the delegation expires and the sweep runs: the notice says it is discarded; #2 approved, the bundle waits for #1",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      expire_delegations()
      Delegation.sweep()
      assert [] == delegations()
      assert commented?("Delegation for @pr_author on this PR has expired")

      assert commented?(
               "I discarded the approval @pr_author gave, which this PR held for its bundle. A reviewer can approve it with `bors r+`."
             )

      refute commented?("still counts")
      assert %{bundle_reviewer: nil} = Repo.get!(Patch, patch.id)

      say(reviewer, "bors r+", 2)
      settle(proj)

      assert nil == queued_link(patch)
      assert nil == queued_link(second)
      assert commented?(@last_unapproved)
    end

    test "and a delegation that expires within a day: the warning says the approval will be discarded",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch, 3_600)
      {patch, _second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      Delegation.sweep()

      assert commented?("your delegation on this PR expires in less than 24 hours")

      assert commented?(
               "The approval you gave, which this PR holds for its bundle, will be discarded when the delegation expires, unless the bundle has entered the queue by then."
             )

      refute commented?("not affected")
    end

    # The giver is recorded, not read from the name the approval is given
    # under.
    test "given as `bors r=reviewer`, then `bors d-`: it is discarded",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)

      say(delegate, "bors r=reviewer")
      settle(proj)
      assert %{bundle_reviewer: "reviewer"} = Repo.get!(Patch, patch.id)

      say(reviewer, "bors d-")
      settle(proj)
      assert commented?("I discarded the approval pr_author gave under a removed delegation")
      assert %{bundle_reviewer: nil} = Repo.get!(Patch, patch.id)

      say(reviewer, "bors r+", 2)
      settle(proj)
      assert nil == queued_link(patch)
      assert nil == queued_link(second)
    end

    # The delegate may still approve, as a reviewer.
    test "by a delegate who is also a reviewer, then `bors d-`: it stays, and the bundle is queued",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      Repo.insert!(%LinkUserProject{user_id: delegate.id, project_id: proj.id})
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()
      refute commented?("I discarded")
      assert commented?("an approval already given under a removed delegation still counts")

      say(reviewer, "bors r+", 2)
      settle(proj)

      assert %{reviewer: "pr_author"} = queued_link(patch)
      assert %{reviewer: "reviewer"} = queued_link(second)
    end

    # `bors d-` runs outside the batcher, which may be calling GitHub for the
    # bundle's activation: it reads the members again before queueing them.
    test "discarded by `bors d-` while the bundle's activation calls GitHub: the bundle is not queued",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      at_preflight(proj, fn -> say(reviewer, "bors r+", 2) end, fn ->
        # What `bors d-` does before it replies.
        delegates = Delegation.delegates(patch.id)
        Permission.undelegate_patch(patch.id)

        assert {:discarded, "pr_author"} =
                 Delegation.approval_after_undelegation(patch, delegates)
      end)

      assert nil == queued_link(patch)
      assert nil == queued_link(second)
      assert commented?(@last_unapproved)
    end

    # `bors d-` runs outside the batcher, which reads the members, checks
    # them and links them to a batch. Either `bors d-` discards the approval
    # and the bundle waits, or the bundle is queued and the approval counts.
    test "`bors d-` while the bundle is linked to its batch: what the reply says is what the queue holds",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      result =
        at_bundle_queueing(proj, fn -> say(reviewer, "bors r+", 2) end, fn ->
          # What `bors d-` does before it replies.
          delegates = Delegation.delegates(patch.id)
          Permission.undelegate_patch(patch.id)
          Delegation.approval_after_undelegation(patch, delegates)
        end)

      case result do
        {:discarded, "pr_author"} ->
          assert nil == queued_link(patch)
          assert nil == queued_link(second)

        :stands ->
          assert %{reviewer: "pr_author"} = queued_link(patch)
          assert %{reviewer: "reviewer"} = queued_link(second)
      end
    end

    test "while the bundle waits for #1's statuses, then the delegation expires: it is discarded when they come",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)

      # #1's statuses are not set: the bundle waits for them.
      update_mock(&put_in(&1, [:files, @h1, "bors.toml"], @waiting_toml))
      poll = poll_set(proj, fn -> say(reviewer, "bors r+", 2) && settle(proj) end)
      assert {:prerun_poll, 1, {:held_approval, _, nil}} = poll
      assert nil == queued_link(second)

      expire_delegations()
      set_status(@h1, %{"pr-ci" => :ok})
      fire(proj, poll)

      assert nil == queued_link(patch)
      assert nil == queued_link(second)
      assert Message.generate_message({:held_approval_dropped, "pr_author"}) in comments()
    end
  end

  test "a reviewer's r+ held for its bundle, the reviewer then taken off the project: #2 approved, it is discarded",
       %{proj: proj, patch: patch, author: author, reviewer: reviewer, other: other} do
    {patch, second} = bundle!(proj, patch, author)
    hold_for_bundle(proj, patch, reviewer)

    Repo.delete_all(from(l in LinkUserProject, where: l.user_id == ^reviewer.id))
    Repo.insert!(%LinkUserProject{user_id: other.id, project_id: proj.id})

    say(other, "bors r+", 2)
    settle(proj)

    assert nil == queued_link(patch)
    assert nil == queued_link(second)
    assert Message.generate_message({:held_approval_dropped, "reviewer"}) in comments()
  end

  describe "a delegate's r+ while bors waits to queue it" do
    test "for a PR status, then `bors d-`, then the status: the wait ends, and bors says why",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      poll = approve_and_wait(proj, patch, delegate)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()
      # The wait cannot be told from the database: the reply claims nothing.
      refute commented?("still counts")
      refute commented?("I discarded")

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      assert @giver_gone in comments()
    end

    test "after a failed read, then `bors d-`, then the next poll: the wait ends, and bors says why",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      poll = approve_and_wait(proj, patch, delegate, get_labels_error: 1)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()

      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      assert @giver_gone in comments()
    end

    test "for a PR status, then the delegation expires, before the sweep, then the status: the wait ends, and bors says why",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      poll = approve_and_wait(proj, patch, delegate)

      expire_delegations()

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert nil == queued_link(patch)
      assert @giver_gone in comments()
    end

    # The ordinary use of the wait.
    test "for a PR status, with the delegation in place: the wait queues it under the delegate",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      poll = approve_and_wait(proj, patch, delegate)

      set_status(@h1, %{"pr-ci" => :ok})
      fire(proj, poll)

      assert %{reviewer: "pr_author", patch: %{commit: @h1}} = queued_link(patch)
    end
  end

  # While bors waits for the statuses, the approval in force is the last one
  # logged, and a wait that is not that approval's ends.
  describe "a wait to queue an approval, and a later approval at the same head and base" do
    test "by another giver, who then may not approve: neither wait queues it, the later one says why, and the first says nothing",
         %{proj: proj, patch: patch, reviewer: reviewer, author: delegate} do
      first = approve_and_wait(proj, patch, reviewer)
      say(reviewer, "bors r-")
      settle(proj)

      delegate!(delegate, patch)
      later = poll_set(proj, fn -> say(delegate, "bors r+") && settle(proj) end)
      assert {:prerun_poll, 1, _} = later

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()

      set_status(@h1, %{"pr-ci" => :ok})
      said = comments()
      assert nil == fire(proj, first)
      assert said == comments()
      assert nil == queued_link(patch)

      assert nil == fire(proj, later)
      assert nil == queued_link(patch)
      assert @giver_gone in comments()
    end

    # Both waits are for the same giver's approval: the first to poll after
    # the statuses queues it, and the other finds it queued.
    test "by the same giver: the first wait queues it, and the later one says it was a duplicate",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer)
      later = poll_set(proj, fn -> say(reviewer, "bors r+") && settle(proj) end)
      assert {:prerun_poll, 1, _} = later

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, first)
      assert %{reviewer: "reviewer"} = queued_link(patch)
      refute @duplicate in comments()

      assert nil == fire(proj, later)
      assert %{reviewer: "reviewer"} = queued_link(patch)
      assert @duplicate in comments()
    end

    # The later approval is refused, and the first stands.
    test "by the same giver, refused for a label that then goes: the first wait queues it",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer, h1: @blocking_toml)

      set_labels(["blocked"])
      assert nil == poll_set(proj, fn -> say(reviewer, "bors r+") && settle(proj) end)
      assert @blocked in comments()
      set_labels([])

      set_status(@h1, %{"pr-ci" => :ok})
      said = comments()
      assert nil == fire(proj, first)
      assert %{reviewer: "reviewer"} = queued_link(patch)
      assert said == comments()
    end
  end

  # A `bors r-`, a close or a draft ends every wait whose approval was given
  # before it, whatever is logged after it.
  describe "a wait to queue an approval, then `bors r-`, and the approval given again at the same head and base" do
    test "refused for a label that then goes: the wait ends at its next poll, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer, h1: @blocking_toml)
      say(reviewer, "bors r-")
      settle(proj)

      set_labels(["blocked"])
      assert nil == poll_set(proj, fn -> say(reviewer, "bors r+") && settle(proj) end)
      assert @blocked in comments()
      set_labels([])

      said = comments()
      assert nil == fire(proj, first)
      set_status(@h1, %{"pr-ci" => :ok})

      assert nil == queued_link(patch)
      assert said == comments()
    end

    test "refused for a failed status that then passes: the wait ends at its next poll, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer, h1: @blocking_toml)
      say(reviewer, "bors r-")
      settle(proj)

      set_status(@h1, %{"pr-ci" => :error})
      assert nil == poll_set(proj, fn -> say(reviewer, "bors r+") && settle(proj) end)
      assert @failed_status in comments()
      set_status(@h1, %{"pr-ci" => :ok})

      said = comments()
      assert nil == fire(proj, first)
      assert nil == queued_link(patch)
      assert said == comments()
    end

    test "which waits too: the first wait ends, saying nothing, and the second queues it",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer)
      say(reviewer, "bors r-")
      settle(proj)

      later = poll_set(proj, fn -> say(reviewer, "bors r+") && settle(proj) end)
      assert {:prerun_poll, 1, _} = later

      set_status(@h1, %{"pr-ci" => :ok})
      said = comments()
      assert nil == fire(proj, first)
      assert nil == queued_link(patch)
      assert said == comments()

      assert nil == fire(proj, later)
      assert %{reviewer: "reviewer"} = queued_link(patch)
      refute @duplicate in comments()
    end

    # The comment's commands run in order: its approval is given after its
    # withdrawal.
    test "in one comment with the `bors r-`, which waits: the first wait ends, and the second queues it",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer)

      later = poll_set(proj, fn -> say(reviewer, "bors r-\nbors r+") && settle(proj) end)
      assert {:prerun_poll, 1, _} = later

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, first)
      assert nil == queued_link(patch)

      assert nil == fire(proj, later)
      assert %{reviewer: "reviewer"} = queued_link(patch)
      refute @duplicate in comments()
    end
  end

  describe "a wait to queue an approval, ended since" do
    test "by a draft, then ready for review, then the approval given again and refused for a label that then goes: the wait ends at its next poll, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      first = approve_and_wait(proj, patch, reviewer, h1: @blocking_toml)
      pr_event("converted_to_draft", draft: true)
      settle(proj)
      pr_event("ready_for_review")
      settle(proj)

      set_labels(["blocked"])
      assert nil == poll_set(proj, fn -> say(reviewer, "bors r+") && settle(proj) end)
      assert @blocked in comments()
      set_labels([])

      set_status(@h1, %{"pr-ci" => :ok})
      said = comments()
      assert nil == fire(proj, first)
      assert nil == queued_link(patch)
      assert said == comments()
    end

    # The retry repeats an approval that nothing withdrew before it.
    test "by `bors r-`, the wait of a member's retry of a reviewer's approval: it ends, and nothing is queued",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      update_mock(&put_in(&1, [:files, @h1, "bors.toml"], @waiting_toml))

      poll = poll_set(proj, fn -> say(member, "bors retry") && settle(proj) end)
      assert {:prerun_poll, 1, _} = poll
      say(reviewer, "bors r-")
      settle(proj)

      set_status(@h1, %{"pr-ci" => :ok})
      said = comments()
      assert nil == fire(proj, poll)
      assert nil == queued_link(patch)
      assert said == comments()
    end
  end

  describe "a wait whose giver is the last approval's" do
    # The retry repeats the approval in its giver's name, and is logged as a
    # retry, which the log's last approval passes over.
    test "a member's retry of a reviewer's approval, which waits: it queues it",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      update_mock(&put_in(&1, [:files, @h1, "bors.toml"], @waiting_toml))

      poll = poll_set(proj, fn -> say(member, "bors retry") && settle(proj) end)
      assert {:prerun_poll, 1, {{"reviewer", giver}, _, _}} = poll
      assert giver == reviewer.id

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert %{reviewer: "reviewer"} = queued_link(patch)
    end

    # `bors r=` names whom the batch records; the giver is who said it.
    test "`bors r=other` by a reviewer, which waits: it queues it under the name given",
         %{proj: proj, patch: patch, reviewer: reviewer} do
      put_mock(h1: @waiting_toml)
      poll = poll_set(proj, fn -> say(reviewer, "bors r=other") && settle(proj) end)
      assert {:prerun_poll, 1, {{"other", giver}, _, _}} = poll
      assert giver == reviewer.id

      set_status(@h1, %{"pr-ci" => :ok})
      assert nil == fire(proj, poll)

      assert %{reviewer: "other"} = queued_link(patch)
    end
  end

  # -- C. a change of base while the approval is written -----------------------

  # An approval held for its bundle is for the pull request into the base it
  # had. It is written under the row's lock, which a change of base takes
  # too, and only while the row has that base.
  describe "an r+ on #1, held for its bundle, whose base is changed while #1's preflight calls GitHub" do
    test "given then: nothing is held, and bors says so",
         %{proj: proj, patch: patch, author: author, reviewer: reviewer} do
      {patch, _second} = bundle!(proj, patch, author)

      at_preflight(proj, fn -> say(reviewer, "bors r+") end, fn ->
        Syncer.sync_patch(proj.id, pr(1, base_ref: "other"))
      end)

      assert %{into_branch: "other", bundle_reviewer: nil} = Repo.get!(Patch, patch.id)
      assert @base_changed in comments()
      refute commented?(@bundle_waiting)
    end

    test "given before, at a poll of its wait: nothing is held, and bors says so",
         %{proj: proj, patch: patch, author: author, reviewer: reviewer} do
      {patch, _second} = bundle!(proj, patch, author)
      poll = approve_and_wait(proj, patch, reviewer)
      set_status(@h1, %{"pr-ci" => :ok})

      at_preflight(proj, fn -> send(batcher(proj), poll) end, fn ->
        Syncer.sync_patch(proj.id, pr(1, base_ref: "other"))
      end)

      assert %{into_branch: "other", bundle_reviewer: nil} = Repo.get!(Patch, patch.id)
      assert @base_changed in comments()
    end
  end

  # What stays: an approval in a waiting or running batch.
  describe "a delegate's r+ already in a waiting batch" do
    test "then `bors d-`: it stays, the reply says it still counts, and it merges",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      say(delegate, "bors r+")
      settle(proj)
      assert %{reviewer: "pr_author"} = queued_link(patch)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()
      assert commented?("an approval already given under a removed delegation still counts")

      assert %{reviewer: "pr_author"} = queued_link(patch)
      assert build(proj, :ok) == "ini" <> @h1
      assert branch("master") == "ini" <> @h1
    end

    test "for its bundle, then `bors d-`: it stays, and the reply says it still counts",
         %{proj: proj, patch: patch, author: delegate, reviewer: reviewer} do
      delegate!(delegate, patch)
      {patch, second} = bundle!(proj, patch, delegate)
      hold_for_bundle(proj, patch, delegate)
      say(reviewer, "bors r+", 2)
      settle(proj)
      assert %{reviewer: "pr_author"} = queued_link(patch)

      say(reviewer, "bors d-")
      settle(proj)
      assert [] == delegations()
      assert commented?("an approval already given under a removed delegation still counts")

      assert %{reviewer: "pr_author"} = queued_link(patch)
      assert %{reviewer: "reviewer"} = queued_link(second)
    end

    test "then the delegation expires and the sweep runs: it stays, and the notice says it still counts",
         %{proj: proj, patch: patch, author: delegate} do
      delegate!(delegate, patch)
      say(delegate, "bors r+")
      settle(proj)

      expire_delegations()
      Delegation.sweep()
      assert [] == delegations()
      assert commented?("the approval @pr_author already gave still counts")

      assert %{reviewer: "pr_author"} = queued_link(patch)
    end
  end

  test "the new replies cannot be parsed as commands" do
    assert [] == Command.parse(Message.generate_message({:approval_giver_gone, "pr_author"}))
    assert [] == Command.parse(Message.generate_message({:held_approval_dropped, "pr_author"}))
  end
end
