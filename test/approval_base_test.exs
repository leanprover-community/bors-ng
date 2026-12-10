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
  alias BorsNG.Database.Attempt
  alias BorsNG.Database.Batch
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
  alias BorsNG.GitHub
  alias BorsNG.Worker.Attemptor
  alias BorsNG.Worker.Batcher
  alias BorsNG.Worker.Batcher.Message
  alias BorsNG.Worker.DelegationInvalidator
  alias BorsNG.Worker.Labeler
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

  # `user` is delegated on the pull request at h1, for a day.
  defp delegate!(user, patch) do
    Permission.delegate(user, patch,
      expires_at:
        NaiveDateTime.utc_now()
        |> NaiveDateTime.truncate(:second)
        |> NaiveDateTime.add(86_400, :second),
      delegated_at_commit: @h1
    )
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

  # What the timer set when the wait began sends: the approval (the name it
  # is given under, and no giver) and the patch as the batcher had it then.
  defp fire_poll(proj, reviewer, armed) do
    pid = batcher(proj)
    send(pid, {:prerun_poll, 1, {{reviewer, nil}, armed, nil}})
    settle(proj)
  end

  # Sends `poll` as its timer would, and returns the next poll that the
  # batcher sets, or nil if it sets none: whether the wait goes on.
  defp fire_and_catch(proj, poll), do: catch_poll(proj, fn -> send(batcher(proj), poll) end)

  # Runs `fun`, and returns the poll that the batcher sets meanwhile, or nil
  # if it sets none: whether a wait begins or goes on.
  defp catch_poll(proj, fun) do
    pid = batcher(proj)
    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [:global])
    :erlang.trace(pid, true, [:call])

    try do
      fun.()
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

    # A bundle's members keep the approval they held while their batch waits
    # or runs. The one in the batch is merged into the branch the batch was
    # made for.
    for delegated <- [false, true] do
      test "while its bundle is in a batch#{if delegated, do: ", with a delegation", else: ""}: the reply claims no discarded approval, and the batch merges it into `side`",
           %{proj: proj, patch: patch, reviewer: reviewer, author: author} do
        if unquote(delegated), do: delegate!(author, patch)

        bundle = Repo.insert!(PatchBundle.new(proj.id))
        Repo.update!(Patch.changeset(patch, %{bundle_id: bundle.id}))
        say(reviewer, "bors r+")
        settle(proj)
        assert %{batch: %{into_branch: "side"}} = queued_link(patch)
        assert %{bundle_reviewer: "reviewer"} = Repo.get!(Patch, patch.id)

        retarget("side", "master")
        settle(proj)

        for ended <- [[:held_approval], [:delegations, :held_approval]] do
          refute WebhookController.base_changed_message("side", "master", ended) in comments()
        end

        assert WebhookController.base_changed_message("side", "master") in comments() ==
                 unquote(delegated)

        assert %{batch: %{into_branch: "side"}} = queued_link(patch)
        assert build(proj, :ok) == "sid" <> @h1
        assert branch("side") == "sid" <> @h1
      end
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

    # The retry repeats it with the base the pull request has, the one bors
    # moved it to, and the head's own bors.toml makes it wait.
    test "is queued by the wait of a retry after bors itself moved the base",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      bors_retargets(patch, "side", "master")
      update_mock(&put_in(&1, [:files, @h1], %{"bors.toml" => @waiting_toml}))

      poll = catch_poll(proj, fn -> say(member, "bors retry") end)
      assert {:prerun_poll, 1, _} = poll
      assert @waiting in comments()
      assert nil == queued_link(patch)

      set_status(@h1, %{"pr-ci" => :ok})
      send(batcher(proj), poll)
      settle(proj)

      assert %{reviewer: "reviewer", batch: %{into_branch: "master"}} = queued_link(patch)
    end

    # An approval given again for a base that is neither of the wait's ends
    # the wait in favour of its own.
    test "repeated by a retry after bors moved the base: the retry's wait ends, saying nothing, once the base is moved again and approved for there",
         %{proj: proj, patch: patch, reviewer: reviewer, member: member} do
      approve_and_fail(proj, patch, reviewer)
      bors_retargets(patch, "side", "master")
      update_mock(&put_in(&1, [:files, @h1], %{"bors.toml" => @waiting_toml}))

      poll = catch_poll(proj, fn -> say(member, "bors retry") end)
      assert {:prerun_poll, 1, _} = poll

      update_mock(&put_in(&1, [:branches, "other"], "oth"))
      update_mock(&put_in(&1, [:files, "other"], %{"bors.toml" => @build_toml}))
      retarget("master", "other")
      say(reviewer, "bors r+")
      settle(proj)
      assert nil == queued_link(patch)

      set_status(@h1, %{"pr-ci" => :ok})
      said = comments()
      assert nil == fire_and_catch(proj, poll)

      assert said == comments()
      assert nil == queued_link(patch)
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
      next = fire_and_catch(proj, {:prerun_poll, 1, {{"reviewer", nil}, armed, nil}})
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

  # -- a change of base that another event reports ------------------------------

  @h2 "h2"

  # A `pull_request` event whose pull request is into `base`, which bors has
  # not stored: its author changed the base, and the `edited` event of that
  # change came after this one, or never. GitHub has the pull request as the
  # event shows it. `fields` are those of `GitHub.Pr`.
  defp pr_event(action, base, fields) do
    pr = struct(pr(base), fields)

    update_mock(fn repo ->
      repo
      |> put_in([:pulls, 1], pr)
      |> put_in([:files, @h2], %{"bors.toml" => @build_toml})
      |> put_in(
        [:pr_commits, 1],
        Enum.map(
          Enum.uniq([@h1, pr.head_sha]),
          &%GitHub.Commit{sha: &1, author_name: "a", author_email: "e"}
        )
      )
    end)

    body = %{
      "repository" => %{"id" => @repo},
      "action" => action,
      "pull_request" => %{
        "number" => 1,
        "title" => "T",
        "body" => "B",
        "state" => Atom.to_string(pr.state),
        "draft" => pr.draft,
        "base" => %{"ref" => base, "repo" => %{"id" => @repo}},
        "head" => %{"sha" => pr.head_sha, "ref" => "feature", "repo" => %{"id" => @repo}},
        "merged_at" => nil,
        "mergeable" => true,
        "user" => %{"id" => 303, "login" => "pr_author", "avatar_url" => "U"}
      }
    }

    body =
      if action == "edited",
        do: Map.put(body, "changes", %{"base" => %{"ref" => %{"from" => "side"}}}),
        else: body

    webhook("pull_request", body)
  end

  # Runs `fun` while GitHub refuses the first `n` comments, and then accepts
  # them again.
  defp refusing_comments(n, fun) do
    GitHub.ServerMock.put_state(Map.put(GitHub.ServerMock.get_state(), :post_comment_error, n))

    try do
      fun.()
    after
      GitHub.ServerMock.put_state(
        Map.put(GitHub.ServerMock.get_state(), :post_comment_error, nil)
      )
    end
  end

  # Runs `fun` while GitHub refuses each comment whose body is in `bodies`,
  # whenever it is posted.
  defp refusing(bodies, fun) do
    update_mock(&Map.put(&1, :refused_comments, bodies))

    try do
      fun.()
    after
      update_mock(&Map.delete(&1, :refused_comments))
    end
  end

  # Runs `fun`, and returns what it returns and whether a process started
  # meanwhile ran the delegation invalidator on `patch`, as a push starts it.
  defp with_invalidator(patch, fun) do
    id = patch.id
    pattern = {DelegationInvalidator, :invalidate_for_patch, 1}
    :erlang.trace_pattern(pattern, true, [:global])
    :erlang.trace(:new_processes, true, [:call])

    try do
      result = fun.()

      started =
        receive do
          {:trace, _, :call, {DelegationInvalidator, :invalidate_for_patch, [^id]}} -> true
        after
          1_000 -> false
        end

      {result, started}
    after
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern(pattern, false, [:global])
    end
  end

  # Runs `fun`, an event, and returns what it returns, then the calls made by
  # the process that cast the event's cancel of the batch for `reason`, in
  # its order: the cancels of the batch and the try, the reconcile of the
  # `delegated` label, and every call to GitHub. Last, how many processes
  # started meanwhile ran the delegation invalidator on `patch`.
  defp event_calls(proj, patch, reason, fun) do
    patterns = [
      {Batcher, :cancel, 3},
      {Attemptor, :cancel, 2},
      {Labeler, :reconcile_delegated, 1},
      {DelegationInvalidator, :invalidate_for_patch, 1},
      {GitHub, :_, :_}
    ]

    Enum.each(patterns, &:erlang.trace_pattern(&1, true, [:global]))
    :erlang.trace(:new_processes, true, [:call])

    try do
      result = fun.()
      settle(proj)
      delivered = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^delivered}, 5_000
      calls = traced_calls([])
      id = patch.id

      handler =
        Enum.find_value(calls, fn
          {pid, {Batcher, :cancel, [_, ^id, ^reason]}} -> pid
          _ -> nil
        end)

      invalidated =
        Enum.count(calls, &match?({_, {DelegationInvalidator, _, [^id]}}, &1))

      {result, for({^handler, call} <- calls, do: call_name(call)), invalidated}
    after
      :erlang.trace(:new_processes, false, [:call])
      Enum.each(patterns, &:erlang.trace_pattern(&1, false, [:global]))
    end
  end

  defp traced_calls(calls) do
    receive do
      {:trace, pid, :call, call} -> traced_calls([{pid, call} | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  defp call_name({Batcher, :cancel, _}), do: :cancel_batch
  defp call_name({Attemptor, :cancel, _}), do: :cancel_try
  defp call_name({Labeler, :reconcile_delegated, _}), do: :label
  defp call_name({GitHub, :post_comment, [_, _, body]}), do: {:comment, body}
  defp call_name({GitHub, :post_comment!, [_, _, body]}), do: {:comment, body}
  defp call_name({GitHub, fun, _}), do: {:github, fun}
  defp call_name({module, fun, _}), do: {module, fun}

  defp attempts(patch), do: Repo.all(Attempt.all_for_patch(patch.id, :incomplete))

  defp approval_ends(patch) do
    Log
    |> where([l], l.patch_id == ^patch.id)
    |> Repo.all()
    |> Enum.map(& &1.cmd)
    |> Enum.filter(&match?({:approval_ended, _}, &1))
  end

  @dropped_delegations WebhookController.base_changed_message("side", "master")
  @draft_message "This pull request is now in draft mode. I removed this PR from the merge queue."

  describe "an event other than the change of base that shows the base changed to `master`" do
    # The pull request's author is delegated at h1; it is queued into `side`,
    # and tried.
    setup %{proj: proj, patch: patch, reviewer: reviewer, author: author} do
      delegate!(author, patch)

      say(reviewer, "bors r+")
      say(reviewer, "bors try")
      settle(proj)
      assert %{batch: %{into_branch: "side"}} = queued_link(patch)
      assert [_] = attempts(patch)
      :ok
    end

    test "a push, with the comment on what the change ended refused: its batch and its try are cancelled, and its delegations checked against h2",
         %{proj: proj, patch: patch} do
      {conn, invalidator} =
        with_invalidator(patch, fn ->
          refusing([@dropped_delegations], fn ->
            pr_event("synchronize", "master", head_sha: @h2)
          end)
        end)

      settle(proj)

      assert 200 == conn.status
      refute @dropped_delegations in comments()
      assert %{commit: @h2, into_branch: "master"} = Repo.get!(Patch, patch.id)
      assert nil == queued_link(patch)
      assert [] == attempts(patch)
      assert invalidator

      poll_batcher(proj)
      assert branch("side") == "sid"
      assert branch("master") == "ini"
    end

    test "a close, with the comment on what the change ended refused: the approval ends, and its batch and its try are cancelled",
         %{proj: proj, patch: patch} do
      conn =
        refusing([@dropped_delegations], fn -> pr_event("closed", "master", state: :closed) end)

      settle(proj)

      assert 200 == conn.status
      refute @dropped_delegations in comments()
      assert %{open: false, into_branch: "master"} = Repo.get!(Patch, patch.id)
      assert [{:approval_ended, :closed}] == approval_ends(patch)
      assert nil == queued_link(patch)
      assert [] == attempts(patch)
    end

    # The draft's own comment comes after its cancel, and the one on the
    # change of base after that. A refused comment of the draft's raises,
    # and bors still says what the change of base ended.
    for {refused, which, status} <- [
          {:none, "both comments posted", 200},
          {:change, "the comment on what the change ended refused", 200},
          {:draft, "the comment on the draft refused", 500}
        ] do
      test "a draft, with #{which}: the approval ends, its batch is cancelled, and bors says what it can",
           %{proj: proj, patch: patch} do
        bodies =
          case unquote(refused) do
            :none -> []
            :change -> [@dropped_delegations]
            :draft -> [@draft_message]
          end

        conn =
          refusing(bodies, fn -> pr_event("converted_to_draft", "master", draft: true) end)

        settle(proj)

        assert unquote(status) == conn.status
        assert @dropped_delegations in comments() == (unquote(refused) != :change)
        assert @draft_message in comments() == (unquote(refused) != :draft)
        assert %{is_draft: true, into_branch: "master"} = Repo.get!(Patch, patch.id)
        assert [{:approval_ended, :draft}] == approval_ends(patch)
        assert nil == queued_link(patch)
      end
    end

    # The batcher's cancel is cast before bors sends anything to GitHub: the
    # row has the event's head and state from the sync on, and a batch that
    # the batcher starts compares the head it stages with the row's.
    test "a push casts its cancels once, before it sends anything to GitHub, and checks its delegations once",
         %{proj: proj, patch: patch} do
      {conn, calls, invalidated} =
        event_calls(proj, patch, :push, fn ->
          pr_event("synchronize", "master", head_sha: @h2)
        end)

      assert 200 == conn.status
      assert [:cancel_batch, :cancel_try | rest] = calls
      refute Enum.any?(rest, &(&1 in [:cancel_batch, :cancel_try]))
      assert :label in rest
      assert {:comment, @dropped_delegations} in rest
      assert 1 == invalidated
      assert nil == queued_link(patch)
      assert [] == attempts(patch)
    end

    test "a close casts its cancels once, before it sends anything to GitHub",
         %{proj: proj, patch: patch} do
      {conn, calls, invalidated} =
        event_calls(proj, patch, :closed, fn ->
          pr_event("closed", "master", state: :closed)
        end)

      assert 200 == conn.status
      assert [:cancel_batch, :cancel_try | rest] = calls
      refute Enum.any?(rest, &(&1 in [:cancel_batch, :cancel_try]))
      assert :label in rest
      assert {:comment, @dropped_delegations} in rest
      assert 0 == invalidated
      assert nil == queued_link(patch)
      assert [] == attempts(patch)
    end

    test "a draft casts its cancel once, before it sends anything to GitHub",
         %{proj: proj, patch: patch} do
      {conn, calls, invalidated} =
        event_calls(proj, patch, :draft, fn ->
          pr_event("converted_to_draft", "master", draft: true)
        end)

      assert 200 == conn.status
      assert [:cancel_batch | rest] = calls
      refute Enum.any?(rest, &(&1 in [:cancel_batch, :cancel_try]))
      assert :label in rest
      assert {:comment, @draft_message} in rest
      assert {:comment, @dropped_delegations} in rest
      assert 0 == invalidated
      assert nil == queued_link(patch)
    end

    # A head that moved under an event that is not a push is handled as a
    # push before bors says what the change of base ended. GitHub refuses
    # every comment while the event is handled: the batcher's on the cancel
    # may come before the one on the change of base.
    test "an edit that also shows h2, with the comment on what the change ended refused: it is handled as a push",
         %{proj: proj, patch: patch} do
      {conn, invalidator} =
        with_invalidator(patch, fn ->
          refusing_comments(1_000, fn -> pr_event("edited", "master", head_sha: @h2) end)
        end)

      settle(proj)

      assert 200 == conn.status
      refute @dropped_delegations in comments()
      assert %{commit: @h2, into_branch: "master"} = Repo.get!(Patch, patch.id)
      assert nil == queued_link(patch)
      assert [] == attempts(patch)
      assert invalidator
    end
  end

  # An edit casts no cancel: bors says what the change of base ended before
  # the edit's own handling, which here warns a bundle whose roots no longer
  # share a base.
  test "an edit that changes the base of a bundle's member: bors says what the change ended, then warns the bundle",
       %{proj: proj, patch: patch, author: author} do
    bundle = Repo.insert!(PatchBundle.new(proj.id))
    Repo.update!(Patch.changeset(patch, %{bundle_id: bundle.id}))

    Repo.insert!(%Patch{
      project_id: proj.id,
      pr_xref: 2,
      title: "T2",
      body: "B",
      commit: "g1",
      into_branch: "side",
      head_ref: "feature-2",
      author_id: author.id,
      open: true,
      bundle_id: bundle.id
    })

    update_mock(&put_in(&1, [:comments, 2], []))
    delegate!(author, patch)

    retarget("side", "master")
    settle(proj)

    warning = Message.generate_message({:bundle_base_edit_mismatch, 1})
    assert [^warning, @dropped_delegations | _] = comments()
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
