defmodule BorsNG.GitHub.ServerMock do
  use GenServer

  @moduledoc """
  Provides a fake connection to GitHub's REST API.

  This is used for unit testing and when running in a "dev" environment,
  like on a local machine.
  It's basically just a genserver frontend for a big map;
  you can put and get its state,
  and other functions will mutate or read subsets of it.

  For example, I can run `iex -S mix phx.server` and do this:

      iex> # Push state to "GitHub"
      iex> alias BorsNG.GitHub
      iex> alias BorsNG.GitHub.ServerMock
      iex> ServerMock.put_state(%{
      ...>   {:installation, 91} => %{ repos: [
      ...>     %GitHub.Repo{
      ...>       id: 14,
      ...>       name: "test/repo",
      ...>       owner: %{
      ...>         id: 6,
      ...>         login: "bors-fanboi",
      ...>         avatar_url: "data:image/svg+xml,<svg></svg>",
      ...>         type: :user
      ...>       }}
      ...>   ] },
      ...>   {{:installation, 91}, 14} => %{
      ...>     branches: %{},
      ...>     commits: %{},
      ...>     comments: %{1 => []},
      ...>     pulls: %{
      ...>       1 => %GitHub.Pr{
      ...>         number: 1,
      ...>         title: "Test",
      ...>         body: "Mess",
      ...>         state: :open,
      ...>         base_ref: "master",
      ...>         head_sha: "00000001",
      ...>         user: %GitHub.User{
      ...>           id: 6,
      ...>           login: "bors-fanboi",
      ...>           avatar_url: "data:image/svg+xml,<svg></svg>"}}},
      ...>     pr_commits: %{
      ...>       1 => [
      ...>         %GitHub.Commit{
      ...>           sha: "00000001",
      ...>           author_name: "Bors Fanboi",
      ...>           author_email: "bors-fanboi@example.com"}
      ...>       ] },
      ...>     statuses: %{},
      ...>     files: %{}}})
      iex> GitHub.get_open_prs!({{:installation, 91}, 14})
      [
        %BorsNG.GitHub.Pr{
          number: 1,
          title: "Test",
          body: "Mess",
          state: :open,
          base_ref: "master",
          head_sha: "00000001",
          user: %BorsNG.GitHub.User{
            id: 6,
            login: "bors-fanboi",
            avatar_url: "data:image/svg+xml,<svg></svg>"}}]
  """

  def start_link do
    GenServer.start_link(__MODULE__, :ok, name: BorsNG.GitHub)
  end

  @type tconn :: BorsNG.GitHub.tconn()
  @type ttoken :: BorsNG.GitHub.ttoken()
  @type trepo :: BorsNG.GitHub.trepo()
  @type tuser :: BorsNG.GitHub.User.t()
  @type tcollaborator :: BorsNG.GitHub.tcollaborator()

  @type tbranch :: bitstring
  @type tcommit :: bitstring

  @type tsynthesized :: %{
          commit_message: bitstring,
          parents: [bitstring]
        }

  @type tstate :: %{
          tconn => %{
            branches: %{tbranch => tcommit},
            comments: %{integer => [bitstring]},
            commits: %{bitstring => tsynthesized},
            statuses: %{tbranch => %{bitstring => :open | :closed | :running}},
            files: %{tbranch => %{bitstring => bitstring | :error}},
            collaborators: [tcollaborator],
            issue_states: %{integer => :open | :closed | :error}
          },
          {:installation, number} => %{
            repos: [trepo]
          },
          :users => %{bitstring => tuser},
          :issue_states => %{{bitstring, integer} => :open | :closed | :error},
          :merge_conflict => integer,
          :create_commit_error => integer,
          :get_pr_error => integer,
          :get_pr_files_error => integer,
          :get_commit_status_error => integer,
          :get_labels_error => integer,
          :list_issues_by_label_error => boolean,
          :get_reviews_error => integer,
          :post_commit_status_error => integer,
          :post_comment_error => integer
        }

  def put_state(state) do
    GenServer.call(BorsNG.GitHub, {:put_state, state})
  end

  def get_state do
    GenServer.call(BorsNG.GitHub, {:get_state})
  end

  def init(:ok) do
    {:ok, %{}}
  end

  def handle_call({:put_state, state}, _from, _) do
    {:reply, :ok, state}
  end

  def handle_call({:get_state}, _from, state) do
    {:reply, state, state}
  end

  def handle_call({type, t, args}, _from, state) do
    {res, state} = do_handle_call(type, t, args, state)
    {:reply, res, state}
  end

  def handle_call(:get_app, _from, state) do
    {:reply, {:ok, "https://github.com/apps/bors-foobar"}, state}
  end

  def handle_call(:get_installation_list, _from, state) do
    list =
      state
      |> Enum.flat_map(fn
        {{{:installation, installation_number}, _repo_number}, _data} ->
          [installation_number]

        {{:installation, installation_number}, _data} ->
          [installation_number]

        _ ->
          []
      end)
      |> Enum.uniq()

    {:reply, {:ok, list}, state}
  end

  # Error injection, counted down like `get_pr_files_error`. The tuple shape
  # matters: the real server answers any non-200 with
  # `{:error, :get_pr, status, pr_xref}` (`server.ex`, `do_handle_call(:get_pr,
  # ...)`), and a call that never reaches it comes back as
  # `{:error, :github_call_timeout, :get_pr}`. The bare `{:error, :get_pr}`
  # below is a mock-only shape, so a caller that only handles *it* looks
  # correct under test and raises in production. Reach for this knob when a
  # test needs a realistic failed read.
  def do_handle_call(
        :get_pr,
        repo_conn,
        params,
        %{get_pr_error: 0} = state
      ) do
    do_handle_call(:get_pr, repo_conn, params, %{state | :get_pr_error => nil})
  end

  def do_handle_call(
        :get_pr,
        _repo_conn,
        {pr_xref},
        %{get_pr_error: n} = state
      )
      when is_integer(n) and n > 0 do
    {{:error, :get_pr, 502, pr_xref}, %{state | :get_pr_error => n - 1}}
  end

  def do_handle_call(:get_pr, repo_conn, {pr_xref}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, pulls} <- Map.fetch(repo, :pulls),
      do: Map.fetch(pulls, pr_xref)
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_pr}, state}
    end
  end

  def do_handle_call(:update_pr, repo_conn, pr, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, pulls} <- Map.fetch(repo, :pulls) do
      pulls = %{pulls | pr.number => pr}
      repo = %{repo | pulls: pulls}
      state = %{state | repo_conn => repo}
      {{:ok, pr}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :update_pr}, state}
    end
  end

  def do_handle_call(:update_pr_base, repo_conn, pr, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, pulls} <- Map.fetch(repo, :pulls) do
      pulls = %{pulls | pr.number => pr}
      repo = %{repo | pulls: pulls}
      state = %{state | repo_conn => repo}
      {{:ok, pr}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :update_pr}, state}
    end
  end

  def do_handle_call(
        :get_pr_files,
        repo_conn,
        params,
        %{get_pr_files_error: 0} = state
      ) do
    do_handle_call(
      :get_pr_files,
      repo_conn,
      params,
      %{state | :get_pr_files_error => nil}
    )
  end

  def do_handle_call(
        :get_pr_files,
        _repo_conn,
        {pr_xref},
        %{get_pr_files_error: n} = state
      )
      when is_integer(n) and n > 0 do
    {{:error, :get_pr_files, 502, pr_xref}, %{state | :get_pr_files_error => n - 1}}
  end

  def do_handle_call(:get_pr_files, repo_conn, {pr_xref}, state) do
    case get_in(state, [repo_conn, :pr_files, pr_xref]) do
      # Explicit per-PR file list (a plain list of filenames).
      filenames when is_list(filenames) ->
        {{:ok, Enum.map(filenames, &%BorsNG.GitHub.File{filename: &1})}, state}

      # Legacy CODEOWNERS shape: :files keyed by the staging commit "Z".
      _ ->
        with {:ok, repo} <- Map.fetch(state, repo_conn),
             {:ok, files} <- Map.fetch(repo, :files),
             {:ok, z_files} <- Map.fetch(files, "Z") do
          files =
            Enum.map(z_files, fn {k, _} ->
              %BorsNG.GitHub.File{filename: k}
            end)

          {{:ok, files}, state}
        else
          _ -> {{:error, :get_pr_files}, state}
        end
    end
  end

  def do_handle_call(:get_pr_compare, repo_conn, {base, head}, state) do
    # Tests put a :compare map on the repo keyed by `{base, head}` whose value
    # is a list of filenames changed between those two refs. Setting
    # :compare_error makes the call fail, to exercise the :unverifiable paths.
    repo = Map.get(state, repo_conn, %{})

    if Map.get(repo, :compare_error, false) do
      {{:error, :get_pr_compare, 502, {base, head}}, state}
    else
      case repo |> Map.get(:compare, %{}) |> Map.fetch({base, head}) do
        {:ok, filenames} ->
          files = Enum.map(filenames, &%BorsNG.GitHub.File{filename: &1})
          {{:ok, files}, state}

        :error ->
          {{:ok, []}, state}
      end
    end
  end

  def do_handle_call(:compare_status, repo_conn, {base, head}, state) do
    # Tests put a :compare_status map on the repo keyed by `{base, head}`
    # whose value is :ahead | :behind | :identical | :diverged. A missing
    # entry is an error (callers are expected to fail closed); setting
    # :compare_error makes the call fail like a GitHub outage.
    repo = Map.get(state, repo_conn, %{})

    if Map.get(repo, :compare_error, false) do
      {{:error, :compare_status, 502, {base, head}}, state}
    else
      case repo |> Map.get(:compare_status, %{}) |> Map.fetch({base, head}) do
        {:ok, status} -> {{:ok, status}, state}
        :error -> {{:error, :compare_status}, state}
      end
    end
  end

  def do_handle_call(:get_pr_commits, repo_conn, {pr_xref}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, pr_commits} <- Map.fetch(repo, :pr_commits),
      do: Map.fetch(pr_commits, pr_xref)
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_pr_commits}, state}
    end
  end

  def do_handle_call(:get_installation_repos, installation_conn, {}, state) do
    with(
      {:ok, installation} <- Map.fetch(state, installation_conn),
      {:ok, repos} <- Map.fetch(installation, :repos),
      do: {:ok, repos}
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_open_prs}, state}
    end
  end

  def do_handle_call(:get_open_prs, repo_conn, {}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, pulls} <- Map.fetch(repo, :pulls),
      do: {:ok, Map.values(pulls) |> Enum.filter(&(&1.state == :open))}
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_open_prs}, state}
    end
  end

  def do_handle_call(:get_open_prs_with_base, repo_conn, {base}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, pulls} <- Map.fetch(repo, :pulls),
      do: {
        :ok,
        Map.values(pulls)
        |> Enum.filter(&(&1.state == :open))
        |> Enum.filter(&(&1.base_ref == base))
      }
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_open_prs_with_base}, state}
    end
  end

  def do_handle_call(:push, repo_conn, {sha, to}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, branches} <- Map.fetch(repo, :branches),
         push_errors <- Map.get(repo, :push_errors, %{}) do
      case Map.fetch(push_errors, to) do
        {:ok, error} ->
          {{:error, :push, error[:error_code], error[:response]}, state}

        _ ->
          branches = %{branches | to => sha}
          repo = %{repo | branches: branches}
          state = %{state | repo_conn => repo}
          {{:ok, sha}, state}
      end
    end
    |> case do
      {{:ok, _}, _} = res -> res
      {{:error, :push, _, _}, _} = res -> res
      _ -> {{:error, :push}, state}
    end
  end

  def do_handle_call(:get_branch, repo_conn, {from}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, branches} <- Map.fetch(repo, :branches) do
      sha =
        case branches[from] do
          nil -> from
          sha -> sha
        end

      {{:ok, %{commit: sha, tree: sha}}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :get_branch}, state}
    end
  end

  def do_handle_call(:delete_branch, repo_conn, {branch}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, branches} <- Map.fetch(repo, :branches) do
      branches = Map.delete(branches, branch)
      repo = %{repo | branches: branches}
      state = %{state | repo_conn => repo}
      {:ok, state}
    end
    |> case do
      {:ok, _} = res -> res
      _ -> {{:error, :get_branch}, state}
    end
  end

  def do_handle_call(:merge_branch, _, _, %{merge_conflict: 0} = state) do
    {{:ok, :conflict}, state}
  end

  def do_handle_call(:merge_branch, repo_conn, params, %{merge_conflict: n} = state)
      when is_integer(n) do
    {result, state} =
      do_handle_call(
        :merge_branch,
        repo_conn,
        params,
        %{state | :merge_conflict => nil}
      )

    {result, %{state | :merge_conflict => n - 1}}
  end

  def do_handle_call(
        :merge_branch,
        repo_conn,
        {%{
           from: from,
           to: to,
           commit_message: _commit_message
         }},
        state
      ) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, branches} <- Map.fetch(repo, :branches) do
      base = branches[to]

      head =
        case branches[from] do
          nil -> from
          head -> head
        end

      nsha = base <> head
      branches = %{branches | to => nsha}
      repo = %{repo | branches: branches}
      state = %{state | repo_conn => repo}
      {{:ok, %{commit: nsha, tree: nsha}}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :merge_branch}, state}
    end
  end

  def do_handle_call(
        :create_commit,
        repo_conn,
        params,
        %{create_commit_error: 0} = state
      ) do
    do_handle_call(
      :create_commit,
      repo_conn,
      params,
      %{state | :create_commit_error => nil}
    )
  end

  def do_handle_call(
        :create_commit,
        _repo_conn,
        _params,
        %{create_commit_error: n} = state
      )
      when is_integer(n) and n > 0 do
    error = {:error, :create_commit, 502, "Bad Gateway", "MOCK-502"}
    {error, %{state | :create_commit_error => n - 1}}
  end

  def do_handle_call(
        :create_commit,
        repo_conn,
        {%{
           tree: tree,
           parents: parents,
           commit_message: commit_message,
           committer: _committer
         }},
        state
      ) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, commits} <- Map.fetch(repo, :commits) do
      nsha = tree

      commits =
        Map.put(commits, nsha, %{
          parents: parents,
          commit_message: commit_message
        })

      repo = %{repo | commits: commits}
      state = %{state | repo_conn => repo}
      {{:ok, nsha}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :create_commit}, state}
    end
  end

  def do_handle_call(
        :synthesize_commit,
        repo_conn,
        {%{
           branch: branch,
           tree: tree,
           parents: parents,
           commit_message: commit_message,
           committer: _committer
         }},
        state
      ) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, branches} <- Map.fetch(repo, :branches),
         {:ok, commits} <- Map.fetch(repo, :commits) do
      nsha =
        parents
        |> Enum.reverse()
        |> Enum.reduce(&<>/2)

      ^nsha = tree

      commits =
        Map.put(commits, nsha, %{
          parents: parents,
          commit_message: commit_message
        })

      branches = Map.put(branches, branch, nsha)
      repo = %{repo | branches: branches}
      repo = %{repo | commits: commits}
      state = %{state | repo_conn => repo}
      {{:ok, nsha}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :synthesize_commit}, state}
    end
  end

  def do_handle_call(:force_push, repo_conn, {sha, to}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, branches} <- Map.fetch(repo, :branches) do
      branches = Map.put(branches, to, sha)
      repo = %{repo | branches: branches}
      state = %{state | repo_conn => repo}
      {{:ok, sha}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :force_push}, state}
    end
  end

  def do_handle_call(
        :get_commit_status,
        repo_conn,
        params,
        %{get_commit_status_error: 0} = state
      ) do
    do_handle_call(
      :get_commit_status,
      repo_conn,
      params,
      %{state | :get_commit_status_error => nil}
    )
  end

  def do_handle_call(
        :get_commit_status,
        _repo_conn,
        _params,
        %{get_commit_status_error: n} = state
      )
      when is_integer(n) and n > 0 do
    {{:error, :get_commit_status, 502}, %{state | :get_commit_status_error => n - 1}}
  end

  def do_handle_call(:get_commit_status, repo_conn, {sha}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, statuses} <- Map.fetch(repo, :statuses),
      do: {:ok, statuses[sha] || %{}}
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_commit_status}, state}
    end
  end

  def do_handle_call(
        :get_labels,
        repo_conn,
        params,
        %{get_labels_error: 0} = state
      ) do
    do_handle_call(
      :get_labels,
      repo_conn,
      params,
      %{state | :get_labels_error => nil}
    )
  end

  def do_handle_call(
        :get_labels,
        _repo_conn,
        {_issue_xref},
        %{get_labels_error: n} = state
      )
      when is_integer(n) and n > 0 do
    {{:error, :get_labels, 502, "Bad Gateway"}, %{state | :get_labels_error => n - 1}}
  end

  def do_handle_call(:get_labels, repo_conn, {issue_xref}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, labels} <- Map.fetch(repo, :labels),
      do: {:ok, labels[issue_xref]}
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:ok, []}, state}
    end
  end

  # The repository's own issues are under its `:issue_states`, others' under the
  # top-level `:issue_states`, keyed by `{"owner/name", number}`.
  def do_handle_call(:get_issue_state, repo_conn, {repo, number}, state) do
    issue_state =
      case repo do
        nil -> get_in(state, [repo_conn, :issue_states, number])
        repo -> get_in(state, [:issue_states, {repo, number}])
      end

    case issue_state do
      # A test maps an issue to `:error` to simulate a failed lookup.
      :error -> {{:error, :get_issue_state, 502, "Bad Gateway"}, state}
      issue_state -> {{:ok, issue_state}, state}
    end
  end

  def do_handle_call(:add_labels, repo_conn, {issue_xref, new_labels}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn) do
      labels = Map.get(repo, :labels, %{})
      existing = labels[issue_xref] || []
      merged = Enum.uniq(existing ++ new_labels)
      repo = Map.put(repo, :labels, Map.put(labels, issue_xref, merged))
      {:ok, %{state | repo_conn => repo}}
    end
    |> case do
      {:ok, state} -> {:ok, state}
      _ -> {{:error, :add_labels}, state}
    end
  end

  def do_handle_call(:remove_label, repo_conn, {issue_xref, label}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn) do
      labels = Map.get(repo, :labels, %{})
      remaining = (labels[issue_xref] || []) -- [label]
      repo = Map.put(repo, :labels, Map.put(labels, issue_xref, remaining))
      {:ok, %{state | repo_conn => repo}}
    end
    |> case do
      {:ok, state} -> {:ok, state}
      _ -> {{:error, :remove_label}, state}
    end
  end

  def do_handle_call(
        :list_issues_by_label,
        _repo_conn,
        {_label},
        %{list_issues_by_label_error: true} = state
      ) do
    {{:error, :list_issues_by_label, 502, "Bad Gateway"}, state}
  end

  def do_handle_call(:list_issues_by_label, repo_conn, {label}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn) do
      result =
        repo
        |> Map.get(:labels, %{})
        |> Enum.filter(fn {_issue_xref, names} -> label in (names || []) end)
        |> Enum.map(fn {issue_xref, names} -> {issue_xref, names} end)

      {{:ok, result}, state}
    end
    |> case do
      {{:ok, _}, _} = res -> res
      _ -> {{:error, :list_issues_by_label}, state}
    end
  end

  def do_handle_call(
        :get_reviews,
        repo_conn,
        params,
        %{get_reviews_error: 0} = state
      ) do
    do_handle_call(
      :get_reviews,
      repo_conn,
      params,
      %{state | :get_reviews_error => nil}
    )
  end

  def do_handle_call(
        :get_reviews,
        _repo_conn,
        {_issue_xref, _sha},
        %{get_reviews_error: n} = state
      )
      when is_integer(n) and n > 0 do
    {{:error, :get_reviews, 502, "Bad Gateway"}, %{state | :get_reviews_error => n - 1}}
  end

  def do_handle_call(:get_reviews, repo_conn, {issue_xref, sha}, state) do
    review_type =
      if is_nil(sha) do
        :reviews
      else
        :up_to_date_reviews
      end

    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, reviews} <- Map.fetch(repo, review_type),
      do: {:ok, reviews[issue_xref]}
    )
    |> case do
      {:ok, _} = res -> {res, state}
      _ -> {{:ok, %{"APPROVED" => 0, "CHANGES_REQUESTED" => 0}}, state}
    end
  end

  def do_handle_call(:get_reviews, repo_conn, {issue_xref}, state) do
    do_handle_call(:get_reviews, repo_conn, {issue_xref, nil}, state)
  end

  def do_handle_call(:get_file, repo_conn, {branch, path}, state) do
    with(
      {:ok, repo} <- Map.fetch(state, repo_conn),
      {:ok, files} <- Map.fetch(repo, :files),
      do: {:ok, files[branch][path]}
    )
    |> case do
      # A test maps a file to `:error` to have its read fail, as the real
      # server answers any status but 200 and 404.
      {:ok, :error} -> {{:error, :get_file, 502, "Bad Gateway", "MOCK-502"}, state}
      {:ok, _} = res -> {res, state}
      _ -> {{:error, :get_file}, state}
    end
  end

  def do_handle_call(:get_repo_tree, repo_conn, {branch}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, files} <- Map.fetch(repo, :files),
         branch_files when is_map(branch_files) <- Map.get(files, branch) do
      # A repo can list branches whose tree is truncated to mirror GitHub's
      # recursive-tree cap; the real server returns this terminal tuple.
      if branch in Map.get(repo, :truncated_trees, []) do
        {{:ok, {:truncated, branch}}, state}
      else
        {{:ok, Map.keys(branch_files)}, state}
      end
    else
      _ -> {{:error, :get_repo_tree}, state}
    end
  end

  def do_handle_call(:get_pr_comments, repo_conn, {number}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, comments} <- Map.fetch(repo, :comments),
         {:ok, c} <- Map.fetch(comments, number) do
      {{:ok, c}, state}
    else
      _ -> {{:ok, []}, state}
    end
  end

  def do_handle_call(:post_comment, repo_conn, params, %{post_comment_error: 0} = state) do
    do_handle_call(:post_comment, repo_conn, params, %{state | :post_comment_error => nil})
  end

  def do_handle_call(:post_comment, _repo_conn, _params, %{post_comment_error: n} = state)
      when is_integer(n) and n > 0 do
    {{:error, :post_comment}, %{state | :post_comment_error => n - 1}}
  end

  # Tests put a :refused_comments list on the repo: a comment with one of
  # those bodies is refused, whenever it is posted.
  def do_handle_call(:post_comment, repo_conn, {number, body}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         false <- body in Map.get(repo, :refused_comments, []),
         {:ok, comments} <- Map.fetch(repo, :comments),
         {:ok, c} <- Map.fetch(comments, number) do
      c = [body | c]
      comments = %{comments | number => c}
      repo = %{repo | comments: comments}
      state = %{state | repo_conn => repo}
      {:ok, state}
    end
    |> case do
      {:ok, state} -> {:ok, state}
      _ -> {{:error, :post_comment}, state}
    end
  end

  def do_handle_call(
        :post_commit_status,
        repo_conn,
        params,
        %{post_commit_status_error: 0} = state
      ) do
    do_handle_call(:post_commit_status, repo_conn, params, %{
      state
      | :post_commit_status_error => nil
    })
  end

  def do_handle_call(
        :post_commit_status,
        _repo_conn,
        _params,
        %{post_commit_status_error: n} = state
      )
      when is_integer(n) and n > 0 do
    {{:error, :post_commit_status}, %{state | :post_commit_status_error => n - 1}}
  end

  def do_handle_call(
        :post_commit_status,
        repo_conn,
        {sha, status, _, _},
        state
      ) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, statuses} <- Map.fetch(repo, :statuses) do
      sha_statuses =
        case Map.has_key?(statuses, sha) do
          false ->
            %{"bors" => status}

          true ->
            statuses
            |> Map.fetch!(sha)
            |> Map.put("bors", status)
        end

      statuses = Map.put(statuses, sha, sha_statuses)
      repo = %{repo | statuses: statuses}
      state = %{state | repo_conn => repo}
      {:ok, state}
    end
    |> case do
      {:ok, state} -> {:ok, state}
      _ -> {{:error, :post_commit_status}, state}
    end
  end

  def do_handle_call(:get_collaborators_by_repo, repo_conn, {}, state) do
    with {:ok, repo} <- Map.fetch(state, repo_conn),
         {:ok, users} <- Map.fetch(repo, :collaborators) do
      {{:ok, users}, state}
    else
      _ ->
        {{:error, :get_collaborators_by_repo}, state}
    end
  end

  def do_handle_call(
        :get_user_by_login,
        _token,
        {login},
        state
      ) do
    with(
      {:ok, users} <- Map.fetch(state, :users),
      do: {:ok, users[login]}
    )
    |> case do
      # A test maps a login to `:error` to simulate a failed lookup.
      {:ok, :error} -> {{:error, :get_user_by_login}, state}
      {:ok, user} -> {{:ok, user}, state}
      _ -> {{:ok, nil}, state}
    end
  end
end
