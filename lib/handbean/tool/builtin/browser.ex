defmodule Handbean.Tool.Builtin.Browser do
  @moduledoc """
  Public browser tool.

  The host fixes `browser_backend` before registry init:

  * `:cli` keeps the `args` + `agent-browser` schema.
  * `:webview` uses a narrow `action` schema against an independent WebView
    session. That is not the system browser; use `open_url` for system UI.

  Execute uses the backend fixed at startup. It does not re-guess from the
  OS, host, or input shape.
  """

  @behaviour Handbean.Agent.Tool

  alias Handbean.Browser.{
    Chrome,
    Cli,
    Policy,
    Result,
    Sequence,
    Session,
    WebViewSession,
    WebViewSupervisor
  }

  alias Handbean.Settings

  @mobile_actions ~w(open snapshot eval click fill back show hide close)

  @impl true
  def name, do: "browser"

  @impl true
  def description do
    case backend() do
      :webview ->
        "Drive the on-device Agent WebView. Pass action (open, snapshot, eval, " <>
          "click, fill, back, show, hide, close). This is not the system browser. " <>
          "Use open_url when the user should leave Handbean and open http(s) " <>
          "in the installed system browser."

      _ ->
        "Browse the web using agent-browser argv. Search with open " <>
          "https://www.google.com/search?q=vitamin%20D3 (URL-encode the query), " <>
          "then snapshot -i; there is no search command. Pass each argument or text payload " <>
          "as a separate string; omit --json and the binary name. Use click @eN, " <>
          "fill @eN text, keyboard type text, or eval for page JavaScript. For known steps use " <>
          "{\"args\":[\"open\",\"https://example.com\"],\"then\":[[\"snapshot\",\"-i\"]]}. " <>
          "Steps run in order and stop on failure. Inspect results before choosing dependent steps."
    end
  end

  @impl true
  def input_schema do
    if backend() == :webview, do: mobile_schema(), else: desktop_schema()
  end

  @impl true
  def max_result_chars, do: 50_000

  @impl true
  def concurrent?, do: false

  @impl true
  def timeout_ms(input) when is_map(input) do
    default = if backend() == :webview, do: 20_000, else: 35_000

    case fetch_timeout(input, default) do
      {:ok, timeout} -> timeout
      {:error, _} -> nil
    end
  end

  def timeout_ms(_input), do: nil

  @impl true
  def execute(input, context) when is_map(input) and is_map(context) do
    case backend() do
      :webview -> execute_webview(input, context)
      :cli -> execute_desktop(input, context)
      _ -> {:error, "browser backend is not configured"}
    end
  end

  def execute(_input, _context), do: {:error, "invalid browser input"}

  @doc """
  Backend fixed at startup.

  Before `fix_backend!/0`, readers see the current host declaration. After it,
  a later host change cannot move schema or execution between CLI and WebView.
  `nil` means the host declared no browser.
  """
  @spec backend() :: :cli | :webview | nil
  def backend do
    case :persistent_term.get({__MODULE__, :backend}, :unfixed) do
      :unfixed -> Handbean.Host.browser_backend()
      backend -> backend
    end
  end

  @doc """
  Freeze the backend selected at registry init.

  Later host changes must not change this tool's schema or execution path.
  Tests that need another backend call `release_backend!/0` first.
  """
  def fix_backend! do
    :persistent_term.put({__MODULE__, :backend}, Handbean.Host.browser_backend())
    :ok
  end

  @doc false
  def release_backend! do
    :persistent_term.erase({__MODULE__, :backend})
    :ok
  end

  defp execute_desktop(input, context) do
    if Sequence.requested?(input) do
      execute_sequence(input, context)
    else
      with {:ok, args} <- fetch_args(input),
           {:ok, timeout_ms} <- fetch_timeout(input),
           {:ok, session_mode} <- fetch_session_mode(input),
           :ok <- reject_sensitive_paths(args, context),
           :ok <- reject_denied(args) do
        run_cli(args, timeout_ms, session_mode, context)
      end
    end
  end

  defp execute_sequence(input, context) do
    with {:ok, commands} <- Sequence.commands(input),
         {:ok, timeout_ms} <- fetch_timeout(input),
         {:ok, session_mode} <- fetch_session_mode(input),
         :ok <- preflight_sequence(commands, context) do
      run_sequence(commands, timeout_ms, session_mode, context)
    end
  end

  defp preflight_sequence(commands, context) do
    Enum.reduce_while(commands, :ok, fn args, :ok ->
      case reject_sensitive_paths(args, context) do
        :ok ->
          case reject_denied(args) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  defp execute_webview(input, context) do
    with {:ok, action} <- fetch_action(input),
         {:ok, session_mode} <- fetch_session_mode(input),
         {:ok, timeout_ms} <- fetch_timeout(input, 20_000),
         :ok <- maybe_reject_url(action, input) do
      run_webview(action, input, session_mode, timeout_ms, context)
    end
  end

  defp run_webview(action, input, session_mode, timeout_ms, context) do
    conversation_id =
      Handbean.Utils.SafeMap.get_any(context, :conversation_id, "conversation_id") ||
        "anon"

    command = %{
      action: action,
      url: field(input, "url"),
      js: field(input, "js"),
      ref: field(input, "ref"),
      value: field(input, "value") || field(input, "text"),
      reason: field(input, "reason"),
      takeover: field(input, "takeover"),
      refs_gen: field(input, "refs_gen")
    }

    cond do
      is_function(context[:browser_webview_runner], 2) ->
        wrap_webview(context[:browser_webview_runner].(command, timeout_ms: timeout_ms))

      WebViewSupervisor.running?() ->
        with {:ok, %{session_id: session_id}} <-
               WebViewSupervisor.ensure(conversation_id, session_mode,
                 workspace_id: context[:workspace_id]
               ) do
          WebViewSession.call(session_id, command, timeout_ms: timeout_ms)
        end

      true ->
        {:error, "on-device browser host is not configured"}
    end
  end

  defp wrap_webview({:ok, text}) when is_binary(text) do
    {:ok, text, %{backend: "webview"}}
  end

  defp wrap_webview({:ok, text, details}) when is_binary(text) and is_map(details) do
    {:ok, text, Map.put_new(details, :backend, "webview")}
  end

  defp wrap_webview({:error, reason, details}) when is_binary(reason) and is_map(details) do
    {:error, reason, Map.put_new(details, :backend, "webview")}
  end

  defp wrap_webview({:error, reason}) when is_binary(reason), do: {:error, reason}
  defp wrap_webview({:error, reason}), do: {:error, inspect(reason)}
  defp wrap_webview(other), do: {:error, inspect(other)}

  defp maybe_reject_url("open", input) do
    case field(input, "url") do
      url when is_binary(url) ->
        if Policy.allowed_navigation_url?(url) do
          :ok
        else
          {:error, "only http(s) URLs are allowed"}
        end

      _ ->
        {:error, "url is required"}
    end
  end

  defp maybe_reject_url(_action, _input), do: :ok

  defp fetch_action(input) do
    case field(input, "action") do
      action when action in @mobile_actions -> {:ok, action}
      nil -> {:error, "action is required"}
      other -> {:error, "unsupported browser action: #{other}"}
    end
  end

  defp run_cli(args, timeout_ms, session_mode, context) do
    with {:ok, opts} <- cli_opts(args, timeout_ms, session_mode, context) do
      run_cli_with_opts(args, opts, context)
    end
  end

  defp run_cli_with_opts(args, opts, context) do
    case Cli.run(args, opts) do
      {:ok, raw} ->
        raw
        |> Result.parse(artifact_dir: artifact_dir(context))
        |> wrap_parsed(context)

      {:error, :missing_binary, binary} ->
        parsed = Result.missing_binary(binary)
        {:error, parsed.content, parsed.details}

      {:error, :deadline} ->
        {:error, "Browser time budget expired before the command started.",
         %{side_effect: :not_started, timed_out: true, failure_category: "timeout"}}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}
    end
  end

  defp run_sequence(commands, timeout_ms, session_mode, context) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    deadline =
      if is_integer(context[:run_deadline]) do
        available = max(context.run_deadline - System.monotonic_time(:millisecond), 0)
        reserve = min(div(available, 4), 1_000)
        min(deadline, context.run_deadline - reserve)
      else
        deadline
      end

    session_command = Enum.find(commands, &(not Policy.inspection?(&1))) || hd(commands)

    with {:ok, opts} <-
           sequence_cli_opts(session_command, timeout_ms, session_mode, context, deadline),
         :ok <- require_sequence_session(session_command, opts) do
      opts = Keyword.put(opts, :deadline_ms, deadline)
      run_sequence_steps(commands, opts, context, deadline, [], length(commands))
    end
  end

  defp sequence_cli_opts(args, timeout_ms, session_mode, context, deadline) do
    with :ok <- check_sequence_deadline(deadline),
         {:ok, name} <- sequence_session_name(args, session_mode, context, deadline),
         {:ok, opts} <-
           cli_opts(args, timeout_ms, session_mode, Map.put(context, :browser_session_name, name)),
         :ok <- check_sequence_deadline(deadline) do
      {:ok, opts}
    end
  catch
    :exit, _reason ->
      {:error, "Browser session could not be prepared; no sequence commands were started.",
       %{side_effect: :unknown}}
  end

  defp sequence_session_name(args, session_mode, context, deadline) do
    cond do
      Policy.inspection?(args) ->
        {:ok, nil}

      is_binary(context[:browser_session_name]) and context[:browser_session_name] != "" ->
        {:ok, context[:browser_session_name]}

      is_binary(context[:conversation_id]) ->
        case Session.ensure(context[:conversation_id], session_mode,
               workspace_id: context[:workspace_id],
               closer: context[:browser_session_closer],
               deadline_ms: deadline
             ) do
          {:ok, %{name: name}} ->
            {:ok, name}

          {:error, :deadline} ->
            {:error, "Browser session preparation timed out; no sequence commands were started.",
             %{side_effect: :unknown, timed_out: true, failure_category: "timeout"}}

          {:error, _reason} ->
            {:error,
             "The managed browser session is unavailable; no sequence commands were started.",
             %{side_effect: :unknown}}
        end

      true ->
        {:error, "A managed browser session is required for a sequence."}
    end
  end

  defp check_sequence_deadline(deadline) do
    if deadline > System.monotonic_time(:millisecond),
      do: :ok,
      else:
        {:error, "Browser time budget expired before the sequence started.",
         %{side_effect: :unknown, timed_out: true, failure_category: "timeout"}}
  end

  defp require_sequence_session(args, opts) do
    if Policy.inspection?(args) or (is_binary(opts[:session_name]) and opts[:session_name] != "") do
      :ok
    else
      {:error, "A managed browser session is required for a sequence."}
    end
  end

  defp run_sequence_steps([], _opts, _context, _deadline, completed, total) do
    sequence_result(:ok, Enum.reverse(completed), nil, total)
  end

  defp run_sequence_steps([args | rest], opts, context, deadline, completed, total) do
    index = length(completed) + 1
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      failure =
        {index, "Time budget expired before this step started.",
         %{side_effect: :not_started, timed_out: true, failure_category: "timeout"}}

      sequence_result(:error, Enum.reverse(completed), failure, total)
    else
      result =
        case reject_sensitive_paths(args, context) do
          :ok -> run_sequence_step(args, Keyword.put(opts, :timeout_ms, remaining), context)
          {:error, reason} -> {:error, reason, %{side_effect: :not_started}}
        end

      case result do
        {:ok, text, details} ->
          run_sequence_steps(
            rest,
            opts,
            context,
            deadline,
            [{index, text, details} | completed],
            total
          )

        {:error, text, details} ->
          sequence_result(:error, Enum.reverse(completed), {index, text, details}, total)

        {:error, text} ->
          sequence_result(:error, Enum.reverse(completed), {index, text, %{}}, total)
      end
    end
  end

  defp run_sequence_step(args, opts, context) do
    run_cli_with_opts(args, opts, context)
  rescue
    _exception -> {:error, "Browser command failed unexpectedly", %{side_effect: :unknown}}
  catch
    :exit, _reason -> {:error, "Browser command exited unexpectedly", %{side_effect: :unknown}}
  end

  defp sequence_result(status, completed, failure, total) do
    count = length(completed)

    header =
      case failure do
        nil ->
          "Browser sequence completed: #{count}/#{total} steps."

        {index, _, _} ->
          "Browser sequence stopped at step #{index}: #{count}/#{total} steps completed."
      end

    step_limit = div(12_000, total)

    output =
      Enum.map(completed, fn {index, text, _details} ->
        "Step #{index}:\n#{bound_sequence_output(text, step_limit)}"
      end)

    output =
      case failure do
        nil ->
          output

        {index, text, failure_details} ->
          note =
            if failure_details[:side_effect] == :not_started do
              "This step and later steps were not started."
            else
              "Later steps were not started. The failed step may have had side effects; " <>
                "inspect the page before retrying."
            end

          ["Step #{index} failed: #{bound_sequence_output(text, step_limit)}\n#{note}" | output]
      end

    details_list =
      Enum.map(completed, &elem(&1, 2)) ++ if(failure, do: [elem(failure, 2)], else: [])

    artifacts = Enum.flat_map(details_list, &(&1[:artifacts] || [])) |> Enum.uniq_by(& &1.path)
    images = Enum.flat_map(details_list, &(&1[:image_sources] || [])) |> Enum.take(2)

    failure_details = if failure, do: elem(failure, 2), else: %{}
    failure_not_started? = failure_details[:side_effect] == :not_started

    details = %{
      completed_steps: count,
      total_steps: total,
      failed_step: if(failure, do: elem(failure, 0)),
      unstarted_steps:
        if(failure, do: total - count - if(failure_not_started?, do: 0, else: 1), else: 0),
      failed_step_side_effect: failure_details[:side_effect] || if(failure, do: :unknown),
      failure_category: failure_details[:failure_category],
      timed_out: failure_details[:timed_out],
      exit_code: failure_details[:exit_code],
      side_effect:
        if(status == :ok,
          do: :committed,
          else: if(count == 0 and failure_not_started?, do: :not_started, else: :unknown)
        ),
      artifacts: artifacts,
      image_sources: images
    }

    {status, Enum.join([header | output], "\n\n"), details}
  end

  defp bound_sequence_output(text, limit) do
    result = Handbean.Utils.Truncate.truncate(text, :head, max_bytes: limit)

    if result.truncated,
      do: result.content <> "\n[Step output truncated; request a narrower result.]",
      else: result.content
  end

  defp wrap_parsed(%{details: %{result_category: "failure"}} = parsed, _context) do
    {:error, parsed.content, parsed.details}
  end

  defp wrap_parsed(parsed, context) do
    sources =
      for artifact <- Enum.take(parsed.details[:artifacts] || [], 2),
          artifact.type == "screenshot",
          do: %{
            path: artifact.path,
            mime_type: artifact.media_type,
            trusted_root: artifact_dir(context)
          }

    {:ok, parsed.content, Map.put(parsed.details, :image_sources, sources)}
  end

  defp reject_sensitive_paths(args, context) do
    if Policy.sensitive_local_path?(args, context[:working_directory]) do
      {:error, Handbean.Security.PathValidator.sensitive_reason()}
    else
      :ok
    end
  end

  defp reject_denied(args) do
    case Policy.classify(args) do
      {:deny, meta} ->
        {:error, meta[:reason] || "Browser command denied", Policy.denial_details(meta)}

      _ ->
        :ok
    end
  end

  defp fetch_args(%{"args" => args}) when is_list(args), do: {:ok, args}
  defp fetch_args(%{args: args}) when is_list(args), do: {:ok, args}
  defp fetch_args(_), do: {:error, "args is required"}

  defp fetch_timeout(input, default \\ 35_000) do
    case field(input, "timeout_ms") do
      nil ->
        {:ok, default}

      value when is_integer(value) and value >= 1 and value <= 300_000 ->
        {:ok, value}

      _ ->
        {:error, "timeout_ms must be an integer between 1 and 300000"}
    end
  end

  defp fetch_session_mode(input) do
    case field(input, "session_mode") || "auto" do
      mode when mode in ["auto", "fresh"] -> {:ok, mode}
      _ -> {:error, "session_mode must be auto or fresh"}
    end
  end

  defp cli_opts(args, timeout_ms, session_mode, context) do
    dir = artifact_dir(context)

    base =
      [
        timeout_ms: timeout_ms,
        session_name: session_name(args, session_mode, context),
        screenshot_dir: dir,
        workspace_path: context[:working_directory]
      ]
      |> maybe_put(:runner, context[:browser_runner])
      |> maybe_put(:executable, context[:browser_executable])
      |> maybe_put(:find_executable, context[:browser_find_executable])
      |> maybe_put(:agent_browser_version, context[:browser_agent_version])

    with {:ok, chrome_opts} <- chrome_browser_options(context) do
      {:ok, Keyword.merge(base, chrome_opts)}
    end
  end

  defp chrome_browser_options(%{browser_cdp_url: url}) when is_binary(url) and url != "" do
    {:ok, cdp_url: url, pin_tab: true}
  end

  defp chrome_browser_options(%{browser_cdp_url: nil}), do: {:ok, []}
  defp chrome_browser_options(_context), do: Chrome.browser_options()

  defp session_name(args, session_mode, context) do
    cond do
      Policy.inspection?(args) ->
        nil

      is_binary(context[:browser_session_name]) ->
        context[:browser_session_name]

      is_binary(context[:conversation_id]) ->
        case Session.ensure(context[:conversation_id], session_mode,
               workspace_id: context[:workspace_id],
               closer: context[:browser_session_closer]
             ) do
          {:ok, %{name: name}} -> name
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp artifact_dir(context) do
    id = context[:conversation_id] || "anon"
    Path.join([Settings.default_global_dir(), "browser", id])
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp field(map, key) when is_map(map) and is_binary(key) do
    Map.get(map, key) || Map.get(map, field_atom(key))
  end

  defp field_atom("args"), do: :args
  defp field_atom("action"), do: :action
  defp field_atom("url"), do: :url
  defp field_atom("js"), do: :js
  defp field_atom("ref"), do: :ref
  defp field_atom("value"), do: :value
  defp field_atom("text"), do: :text
  defp field_atom("reason"), do: :reason
  defp field_atom("takeover"), do: :takeover
  defp field_atom("refs_gen"), do: :refs_gen
  defp field_atom("timeout_ms"), do: :timeout_ms
  defp field_atom("session_mode"), do: :session_mode
  defp field_atom(_), do: nil

  defp desktop_schema do
    %{
      type: "object",
      additionalProperties: false,
      required: ["args"],
      properties: %{
        args: %{
          type: "array",
          items: %{type: "string"},
          description:
            "agent-browser argv. Search with open and a URL-encoded HTTPS search-results URL; there is no search command. Keep each text payload in one item; omit --json and the binary name."
        },
        then: %{
          type: "array",
          minItems: 1,
          maxItems: 7,
          items: %{type: "array", minItems: 1, items: %{type: "string"}},
          description:
            "Subsequent argv arrays in the same session. Stops on failure; only combine steps whose inputs are already known."
        },
        timeout_ms: %{
          type: "integer",
          minimum: 1,
          maximum: 300_000,
          description: "Total sequence or single-call watchdog in milliseconds."
        },
        session_mode: %{
          type: "string",
          enum: ["auto", "fresh"],
          default: "auto",
          description: "auto reuses this conversation's browser; fresh starts a new one."
        }
      }
    }
  end

  defp mobile_schema do
    %{
      type: "object",
      additionalProperties: false,
      required: ["action"],
      properties: %{
        action: %{
          type: "string",
          enum: @mobile_actions,
          description: "Browser command against this conversation's independent WebView session."
        },
        url: %{type: "string", description: "http(s) URL for open."},
        js: %{type: "string", description: "JavaScript for eval. Result is an ordinary string."},
        ref: %{type: "string", description: "data-handbean-ref from the last snapshot."},
        value: %{type: "string", description: "Value for fill."},
        text: %{type: "string", description: "Alias for fill value."},
        reason: %{type: "string", description: "Human-visible reason when requesting takeover."},
        takeover: %{type: "boolean", description: "If true, show asks the user to take control."},
        refs_gen: %{type: "integer", description: "Snapshot generation; stale refs are rejected."},
        timeout_ms: %{
          type: "integer",
          minimum: 1,
          maximum: 300_000,
          description: "Per-call wait in milliseconds."
        },
        session_mode: %{
          type: "string",
          enum: ["auto", "fresh"],
          default: "auto",
          description:
            "auto reuses this conversation's WebView; fresh rebuilds the page and generation. Shared profile cookies are not cleared."
        }
      }
    }
  end
end
