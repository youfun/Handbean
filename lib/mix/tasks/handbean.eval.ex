defmodule Mix.Tasks.Handbean.Eval do
  use Mix.Task

  @shortdoc "Run isolated current/candidate summary and agent evaluations"
  @moduledoc """
  Runs the production Handbean compactor and Coordinator paths in an isolated
  database and workspace under this checkout.

      mix handbean.eval --model PROVIDER/MODEL --candidate PATH [options]
      mix handbean.eval --rejudge ARTIFACT --judge-model PROVIDER/MODEL [options]

  The default corpus is `priv/evals/summary_agent_cases.json`. A candidate file
  has schema version 1, a version label, `summary.system`, `summary.user`, and
  `agent.system` strings. Results contain observed paired outcomes and never
  claim statistical non-inferiority.

  Options:

    * `--cases PATH` - case corpus
    * `--candidate PATH` - candidate prompt file (required for a new run)
    * `--model ID` - composite model id (required for a new run)
    * `--judge-model ID` - optional semantic judge; without it fact/absent probes are unjudged
    * `--reasoning LEVEL` / `--judge-reasoning LEVEL`
    * `--repetitions N` - paired repetitions, default 1
    * `--output DIR` - output directory under this checkout
    * `--max-turns N`, `--timeout-ms N`, `--max-output-tokens N`, `--context-window N`
    * `--rejudge PATH` - rescore a saved artifact without rerunning tasks
  """

  alias Handbean.Agent.{Config, ModelConfig, Reasoning}
  alias Handbean.Evaluation.{Artifact, CaseFile, Runner}

  @default_cases "priv/evals/summary_agent_cases.json"
  @integer_options ~w(repetitions max_turns timeout_ms max_output_tokens context_window)a
  @switches [
    cases: :string,
    candidate: :string,
    model: :string,
    judge_model: :string,
    reasoning: :string,
    judge_reasoning: :string,
    repetitions: :integer,
    output: :string,
    max_turns: :integer,
    timeout_ms: :integer,
    max_output_tokens: :integer,
    context_window: :integer,
    rejudge: :string
  ]

  @impl true
  def run(args) do
    ensure_not_started!()
    Mix.Task.run("loadpaths")
    Mix.Task.run("compile")
    Mix.Task.run("app.config")

    {options, rest, invalid} = OptionParser.parse(args, strict: @switches)
    validate_cli!(options, rest, invalid)

    output = output_path(options[:output])

    if options[:rejudge] do
      run_rejudge(options, output)
    else
      run_evaluation(options, output)
    end
  end

  defp run_evaluation(options, output) do
    case_path = workspace_path(options[:cases] || @default_cases)
    candidate_path = workspace_path(required!(options, :candidate))
    model = resolve_model!(required!(options, :model), options[:reasoning] || "medium")
    judge = maybe_resolve_model(options[:judge_model], options[:judge_reasoning] || "medium")
    {:ok, cases} = load_or_raise(CaseFile.load(case_path), "case file")
    {:ok, candidate} = load_or_raise(load_candidate(candidate_path), "candidate file")

    budget = %{
      max_turns: positive_option!(options, :max_turns, 8),
      timeout_ms: positive_option!(options, :timeout_ms, 180_000),
      max_output_tokens: positive_option!(options, :max_output_tokens, 4_096),
      context_window: positive_option!(options, :context_window, 200_000)
    }

    isolated = start_isolated!(output, model)

    provider_config = Map.put(model.provider_config, :max_tokens, budget.max_output_tokens)
    model = %{model | provider_config: provider_config}

    runner_options = %{
      cases: cases,
      case_path: Path.relative_to(case_path, File.cwd!()),
      candidate: candidate,
      candidate_path: Path.relative_to(candidate_path, File.cwd!()),
      model: model,
      judge: judge,
      repetitions: positive_option!(options, :repetitions, 1),
      budget: budget,
      data_root: isolated.data,
      workspace_root: isolated.workspace
    }

    {:ok, artifact} = load_or_raise(Runner.run(runner_options), "evaluation")
    {:ok, paths} = load_or_raise(Artifact.write(output, artifact), "artifact write")
    print_result(paths)
  end

  defp run_rejudge(options, output) do
    artifact_path = workspace_path(options[:rejudge])
    judge_model = required!(options, :judge_model)
    judge = resolve_model!(judge_model, options[:judge_reasoning] || "medium")
    {:ok, artifact} = load_or_raise(Artifact.load(artifact_path), "artifact")
    _isolated = start_isolated!(output, judge)
    {:ok, rescored} = Runner.rejudge(artifact, judge)
    {:ok, paths} = load_or_raise(Artifact.write(output, rescored), "artifact write")
    print_result(paths)
  end

  defp start_isolated!(output, selected_model) do
    ensure_fresh_output!(output)
    data = Path.join(output, "data")
    workspace = Path.join(output, "workspace")
    database = Path.join(data, "handbean.db")
    models = Path.join(data, "models.json")
    workspaces = Path.join(data, "workspaces.json")

    Enum.each([data, workspace], &File.mkdir_p!/1)
    File.write!(models, Handbean.JSON.encode!(isolated_model_catalog(selected_model)))
    System.put_env("HANDBEAN_MODELS_FILE", models)
    System.put_env("HANDBEAN_WORKSPACES_FILE", workspaces)
    System.put_env("HANDBEAN_GLOBAL_SETTINGS_FILE", Path.join(data, "settings.json"))

    Handbean.Host.put!(%{
      data_dir: data,
      browser_backend: nil,
      terminal: false,
      mcp: false,
      dist: false,
      shell: true,
      shell_jobs: true,
      shell_isolation: :platform_required
    })

    Application.put_env(:handbean, :chrome_control, false)
    Application.put_env(:handbean, :extension_hot_reload, false)
    Application.put_env(:handbean, :recover_transcripts, false)

    repo_config =
      :handbean
      |> Application.get_env(Handbean.Repo, [])
      |> Keyword.put(:database, database)
      |> Keyword.put(:pool_size, 1)
      |> Keyword.put(:pool_count, 1)

    Application.put_env(:handbean, Handbean.Repo, repo_config)

    endpoint_config = Application.get_env(:handbean, HandbeanWeb.Endpoint, [])

    Application.put_env(
      :handbean,
      HandbeanWeb.Endpoint,
      Keyword.put(endpoint_config, :server, false)
    )

    {:ok, _apps} = Application.ensure_all_started(:ecto_sql)

    {:ok, _result, _apps} =
      Ecto.Migrator.with_repo(Handbean.Repo, fn repo ->
        Ecto.Migrator.run(repo, Handbean.Paths.migrations_dir(), :up, all: true)
      end)

    {:ok, _apps} = Application.ensure_all_started(:handbean)
    %{data: data, workspace: workspace}
  end

  defp isolated_model_catalog(model) do
    entry = model.catalog_entry

    model_entry = %{
      "id" => model.model_id,
      "name" => Map.get(entry, :name) || model.model_id,
      "enabled" => true,
      "input" => Map.get(entry, :input, []),
      "reasoning" => Map.get(entry, :reasoning),
      "reasoningLevels" => Map.get(entry, :reasoning_levels, []),
      "defaultReasoning" => Map.get(entry, :default_reasoning),
      "thinkingLevelMap" => Map.get(entry, :thinking_level_map, %{}),
      "contextWindow" => Map.get(entry, :context_window),
      "maxTokens" => Map.get(entry, :max_tokens)
    }

    provider = %{
      "provider" => model.provider_config[:provider],
      "api" => json_api(model.provider_config[:api]),
      "models" => [model_entry]
    }

    %{
      "defaultProvider" => model.provider_id,
      "defaultModel" => model.model_id,
      "providers" => %{model.provider_id => provider}
    }
  end

  defp json_api(:openai), do: "openai-chat-completions"
  defp json_api(:openai_responses), do: "openai-responses"
  defp json_api(:anthropic), do: "anthropic-messages"
  defp json_api(:stepfun), do: "stepfun"
  defp json_api(:cursor_agent), do: "cursor-agent"
  defp json_api(:openai_codex_responses), do: "openai-codex-responses"
  defp json_api(api) when is_atom(api), do: Atom.to_string(api)
  defp json_api(api) when is_binary(api), do: api
  defp json_api(_api), do: "openai-chat-completions"

  defp ensure_fresh_output!(output) do
    case File.ls(output) do
      {:error, :enoent} -> :ok
      {:ok, []} -> :ok
      {:ok, _entries} -> Mix.raise("Output directory must be new or empty: #{output}")
      {:error, reason} -> Mix.raise("Cannot inspect output directory: #{inspect(reason)}")
    end
  end

  defp resolve_model!(composite_id, reasoning) do
    entry = Enum.find(ModelConfig.all_global_models(), &(&1.id == composite_id))

    with %{provider_id: provider_id} <- entry,
         {:ok, provider_config, model_id} <- ModelConfig.resolve_global_model(composite_id) do
      provider_config = Reasoning.apply_provider_options(provider_config, entry, reasoning)
      api = provider_config[:api]

      %{
        composite_id: composite_id,
        provider_id: provider_id,
        model_id: model_id,
        reasoning: reasoning,
        catalog_entry: entry,
        provider_config: provider_config,
        provider: Config.resolve_provider_from_api(api, model_id, provider_config[:provider])
      }
    else
      nil -> Mix.raise("Model #{composite_id} is not configured")
      {:error, reason} -> Mix.raise("Cannot resolve model #{composite_id}: #{reason}")
    end
  end

  defp maybe_resolve_model(nil, _reasoning), do: nil
  defp maybe_resolve_model(model, reasoning), do: resolve_model!(model, reasoning)

  defp load_candidate(path) do
    with {:ok, stat} <- File.stat(path),
         true <- stat.size <= 1_000_000,
         {:ok, body} <- File.read(path),
         {:ok, candidate} <- Handbean.JSON.decode(body),
         :ok <- validate_candidate(candidate) do
      {:ok, candidate}
    else
      false -> {:error, :candidate_file_too_large}
      error -> error
    end
  end

  defp validate_candidate(candidate) when is_map(candidate) do
    allowed = ~w(schema_version version summary agent)

    with [] <- Map.keys(candidate) -- allowed,
         1 <- candidate["schema_version"],
         true <- present?(candidate["version"]),
         %{"system" => summary_system, "user" => summary_user} <- candidate["summary"],
         true <- present?(summary_system) and present?(summary_user),
         %{"system" => agent_system} <- candidate["agent"],
         true <- present?(agent_system) do
      :ok
    else
      _ -> {:error, :invalid_candidate}
    end
  end

  defp validate_candidate(_candidate), do: {:error, :invalid_candidate}

  defp present?(value), do: is_binary(value) and value != "" and byte_size(value) <= 200_000

  defp validate_cli!(options, rest, invalid) do
    if rest != [] or invalid != [] do
      Mix.raise("Unexpected arguments: #{inspect(rest ++ invalid)}")
    end

    Enum.each(@integer_options, fn key ->
      case options[key] do
        nil ->
          :ok

        value when is_integer(value) and value > 0 ->
          :ok

        _ ->
          Mix.raise("--#{key |> Atom.to_string() |> String.replace("_", "-")} must be positive")
      end
    end)

    cond do
      options[:rejudge] && options[:candidate] ->
        Mix.raise("--rejudge cannot be combined with --candidate")

      options[:rejudge] && options[:model] ->
        Mix.raise("--rejudge uses --judge-model, not --model")

      options[:rejudge] ->
        :ok

      is_nil(options[:candidate]) or is_nil(options[:model]) ->
        Mix.raise("--model and --candidate are required")

      true ->
        :ok
    end
  end

  defp required!(options, key) do
    options[key] ||
      Mix.raise("--#{key |> Atom.to_string() |> String.replace("_", "-")} is required")
  end

  defp positive_option!(options, key, default), do: options[key] || default

  defp output_path(nil) do
    suffix = DateTime.utc_now() |> Calendar.strftime("%Y%m%dT%H%M%SZ")
    output_path("tmp/evals/#{suffix}-#{String.slice(Ecto.UUID.generate(), 0, 8)}")
  end

  defp output_path(path), do: workspace_path(path)

  defp workspace_path(path) when is_binary(path) do
    root = canonical_path!(File.cwd!())
    expanded = path |> Path.expand(root) |> canonical_path!()

    if expanded == root or String.starts_with?(expanded, root <> "/") do
      expanded
    else
      Mix.raise("Path must stay inside the current checkout: #{path}")
    end
  end

  defp canonical_path!(path) do
    case Handbean.Security.PathValidator.canonicalize(path) do
      {:ok, canonical} -> canonical
      {:error, reason} -> Mix.raise("Cannot resolve path safely: #{inspect(reason)}")
    end
  end

  defp ensure_not_started! do
    if Enum.any?(Application.started_applications(), fn {app, _description, _version} ->
         app == :handbean
       end) do
      Mix.raise(
        "handbean.eval must start in a fresh Mix VM so isolation can be applied before Repo starts"
      )
    end
  end

  defp load_or_raise({:ok, value}, _label), do: {:ok, value}

  defp load_or_raise({:error, reason}, label),
    do: Mix.raise("Cannot load #{label}: #{inspect(reason)}")

  defp print_result(paths) do
    Mix.shell().info("Wrote #{Path.relative_to(paths.artifact, File.cwd!())}")
    Mix.shell().info("Wrote #{Path.relative_to(paths.report, File.cwd!())}")
  end
end
