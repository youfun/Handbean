defmodule Handbean.Tool.Builtin.Bash do
  @moduledoc """
  Execute shell commands with timeout control and process tree killing.

  Uses Port-based execution with scroll buffer, output truncation (tail strategy),
  and process group killing on timeout.

  Before a process starts, a best-effort precheck rejects commands that name
  sensitive credential paths. The OS sandbox leaves the host filesystem readable,
  so this precheck closes that hole. It is not a shell policy engine: quotes,
  variable expansion, globs, and encoded payloads are not fully solved.
  `unsandboxed=true` does not skip the precheck and does not grant those reads.
  """

  @behaviour Handbean.Agent.Tool

  @max_output_bytes 50_000

  @impl true
  def name, do: "bash"

  @impl true
  def description do
    "Run bash; returns stdout/stderr. Use Unix commands and forward-slash paths even on Windows. " <>
      sandbox_description() <>
      "Credential-path commands are rejected even in yolo/unsandboxed mode; this precheck is not a full shell parser. " <>
      job_description() <>
      "If running, poll job_status with the returned cursor, not bash sleep. For stdin use job=true, " <>
      "then job_write with the same job_id. Pipes, not a PTY. Finish jobs before ending the run: " <>
      "run end cancels unfinished jobs. Not a detached server; escaped process-group descendants are not contained."
  end

  @impl true
  def hint do
    if Handbean.Platform.ProcessSandbox.os_enforced?() do
      "Read the command's stderr before retrying. Change the command, or its timeout and " <>
        "working_directory, from that error. Retry with unsandboxed=true only after a sandbox " <>
        "write denial; that asks the user for approval and does not bypass credential-path checks."
    else
      "This platform has no OS sandbox. Do not retry the same command; that is not a write denial. " <>
        "Bash already uses the unsandboxed approval gate here (yolo auto-approves). " <>
        "job=true is not available. Credential-path checks still apply."
    end
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        command: %{
          type: "string",
          description:
            "Bash command. Use Unix commands/forward slashes; set cwd instead of prefixing cd."
        },
        timeout: %{type: "integer", description: "Timeout in seconds", default: 120},
        job: %{type: "boolean", default: false, description: "Explicit run-scoped job mode"},
        wait_ms: %{
          type: "integer",
          minimum: 1,
          maximum: 5_000,
          default: 1_000,
          description: "Launch wait: positive, capped at 5s and half the tool timeout."
        },
        cwd: %{
          type: "string",
          description:
            "Workspace subdirectory override; external directories need per-call approval unless yolo."
        },
        unsandboxed: %{
          type: "boolean",
          default: false,
          description:
            if Handbean.Platform.ProcessSandbox.os_enforced?() and Handbean.Host.shell_jobs?() do
              "Outside OS sandbox: only after a needed write is denied, with approval. Yolo is already unsandboxed. Credential paths remain forbidden."
            else
              "No OS sandbox; omit this flag. Bash requires approval unless yolo. Credential paths remain forbidden."
            end
        }
      },
      required: ["command"]
    }
  end

  @impl true
  def max_result_chars, do: @max_output_bytes + 5_000

  @impl true
  def concurrent?, do: false

  @impl true
  def timeout_ms(%{"job" => true}), do: nil

  def timeout_ms(input) when is_map(input) do
    case Map.get(input, "timeout", 120) do
      seconds when is_integer(seconds) and seconds in 1..3_600 -> seconds * 1_000
      _ -> nil
    end
  end

  def timeout_ms(_input), do: nil

  @impl true
  def execute(%{"command" => command} = input, context) do
    timeout_sec = Map.get(input, "timeout", 120)
    working_directory = context[:working_directory]

    with :ok <- validate_timeout(timeout_sec),
         :ok <- validate_command(command),
         :ok <- preflight_cwd(Map.get(input, "cwd"), working_directory),
         {:ok, cwd} <- resolve_cwd(Map.get(input, "cwd"), working_directory, context),
         :ok <- preflight_sensitive(command, cwd) do
      unsandboxed? = unsandboxed_execution?(input, context)

      case {Map.get(input, "job", false), Handbean.Host.shell_jobs?()} do
        {true, false} ->
          {:error, "job=true is not available on this host"}

        {true, true} ->
          start_job(command, timeout_sec, cwd, input, context, unsandboxed?)

        {false, _} ->
          if unsandboxed? or not managed_context?(context) do
            execute_command(command, timeout_sec, cwd, context, unsandboxed?)
          else
            managed_command(command, timeout_sec, cwd, input, context)
          end

        _ ->
          {:error, "job must be a boolean"}
      end
    end
  end

  def execute(_input, _context) do
    {:error, "command is required"}
  end

  @doc false
  def unsandboxed_execution?(input, context \\ %{}) when is_map(input) and is_map(context) do
    Map.get(input, "unsandboxed") == true or yolo?(context) or
      not Handbean.Platform.ProcessSandbox.os_enforced?()
  end

  defp yolo?(context) do
    Handbean.Utils.SafeMap.get_any(context, :approval_mode, "approval_mode") in [:yolo, "yolo"] or
      Handbean.Utils.SafeMap.get_any(context, :delegated_approval, "delegated_approval") in [
        :yolo,
        "yolo"
      ]
  end

  # ── Validation ──

  defp validate_timeout(seconds) when is_integer(seconds) and seconds in 1..3_600, do: :ok
  defp validate_timeout(_), do: {:error, "timeout must be an integer from 1 to 3600 seconds"}

  defp validate_command(cmd) when not is_binary(cmd) or byte_size(cmd) == 0 do
    {:error, "command must be a non-empty string"}
  end

  defp validate_command(_), do: :ok

  @doc false
  @spec preflight_sensitive(String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def preflight_sensitive(command, cwd \\ nil) do
    Handbean.Security.PathValidator.reject_sensitive_command(command, cwd)
  end

  defp preflight_cwd(nil, _working_directory), do: :ok

  defp preflight_cwd(path, working_directory) when is_binary(path) do
    base = working_directory || File.cwd!()
    Handbean.Security.PathValidator.reject_sensitive_command(path, base)
  end

  defp preflight_cwd(_path, _working_directory), do: :ok

  defp resolve_cwd(nil, working_directory, _context), do: {:ok, working_directory}

  defp resolve_cwd(path, working_directory, context) do
    cwd =
      if Path.type(path) == :absolute do
        Path.expand(path)
      else
        wd = working_directory || File.cwd!()
        Path.expand(Path.join(wd, path))
      end

    # Validate cwd stays within workspace boundary (resolving symlinks)
    case working_directory do
      nil ->
        {:ok, cwd}

      wd ->
        resolved_cwd = Handbean.Security.PathValidator.resolve_symlink(cwd)
        resolved_wd = Handbean.Security.PathValidator.resolve_symlink(Path.expand(wd))

        if Handbean.Agent.Tool.outside_workspace_allowed?(context, resolved_cwd, :execute) or
             String.starts_with?(resolved_cwd, resolved_wd <> "/") or resolved_cwd == resolved_wd do
          if cwd == "/" or File.dir?(cwd) do
            {:ok, resolved_cwd}
          else
            {:error, "cwd #{path} is not a directory"}
          end
        else
          {:error, "Path traversal blocked: cwd #{path} is outside workspace #{wd}"}
        end
    end
  end

  # ── Execution ──

  # Soft wait decides only how long this call blocks. The command starts once;
  # a still-running result is the same job and must be polled, not relaunched.
  defp managed_context?(context) do
    is_binary(context[:conversation_id]) and context[:conversation_id] != "" and
      is_binary(context[:run_id]) and context[:run_id] != "" and
      is_binary(context[:working_directory]) and context[:working_directory] != "" and
      is_binary(context[:tool_call_id]) and context[:tool_call_id] != ""
  end

  defp managed_command(command, timeout_sec, cwd, input, context) do
    result = start_job(command, timeout_sec, cwd, input, context, false)

    case result do
      {:ok, text, meta} ->
        {:ok, text, Map.merge(meta || %{}, %{side_effect: :unknown, recovery: :poll})}

      {:error, reason} when is_binary(reason) ->
        if String.contains?(reason, "requires trusted") or String.contains?(reason, "unavailable") or
             String.contains?(reason, "not open") do
          execute_command(command, timeout_sec, cwd, context, false)
        else
          {:error, reason}
        end

      other ->
        other
    end
  end

  defp start_job(command, timeout_sec, cwd, input, context, unsandboxed?) do
    command
    |> Handbean.Jobs.start(
      cwd,
      timeout_sec * 1_000,
      Map.get(input, "wait_ms", 1_000),
      context,
      sandboxed: not unsandboxed?
    )
    |> Handbean.Jobs.format()
  end

  defp execute_command(command, timeout_sec, cwd, context, unsandboxed?) do
    working_directory = context[:working_directory]
    capture = Handbean.WorkspaceChangeCapture.start(working_directory)
    timeout_ms = timeout_sec * 1000
    sandboxed? = working_directory != nil and not unsandboxed?
    # Workspace identity also selects project shell settings and captured env;
    # `:sandboxed` independently controls OS confinement.
    opts = [
      workspace_path: working_directory,
      authorized_cwd: cwd,
      sandboxed: sandboxed?
    ]

    opts =
      if is_pid(Process.get(:tool_owner)),
        do: Keyword.put(opts, :owner, Process.get(:tool_owner)),
        else: opts

    result = Handbean.Platform.ProcessRunner.run_bash(command, cwd, timeout_ms, opts)
    capture_result = Handbean.WorkspaceChangeCapture.finish(capture, context)
    capture_result = Handbean.WorkspaceChangeCapture.persist(capture_result, context)
    changes = capture_result.changes

    case result do
      {:ok, output, %{exit_code: code} = meta} when sandboxed? and code != 0 ->
        {:ok, output <> sandbox_hint(output), put_changes(meta, capture_result)}

      {:ok, output, meta} ->
        {:ok, output, put_changes(meta, capture_result)}

      {:error, reason} when changes != [] or capture_result.truncated ->
        {:error, reason, put_changes(%{side_effect: :unknown}, capture_result)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put_changes(meta, %{changes: changes} = capture) do
    meta = if changes == [], do: meta, else: Map.put(meta, :changes, changes)

    if capture.truncated do
      Map.merge(meta, %{
        truncated: true,
        partial: true,
        omitted_paths: capture.omitted_paths,
        capture_reason: Map.get(capture, :reason)
      })
    else
      meta
    end
  end

  defp sandbox_description do
    if Handbean.Platform.ProcessSandbox.os_enforced?() do
      "OS sandbox (Bubblewrap/Seatbelt): host files readable, writes limited to workspace/$TMPDIR, network unrestricted. " <>
        "Only after a needed write fails with 'Operation not permitted' or 'Read-only file system', " <>
        "retry unsandboxed=true with approval unless yolo. "
    else
      "No OS sandbox or workspace confinement: every command needs approval unless yolo. " <>
        "Omit unsandboxed=true; there is no sandbox write denial to retry. "
    end
  end

  defp job_description do
    if Handbean.Host.shell_jobs?() do
      "Set job=true for a run-scoped job (Linux and macOS). The launch wait is capped at 5s; "
    else
      "job=true is not available on this host. The launch wait is capped at 5s; "
    end
  end

  defp sandbox_hint(output) do
    if output =~ "Operation not permitted" or output =~ "Read-only file system" do
      "\n\n[sandbox] A write outside the workspace and $TMPDIR may have been blocked. " <>
        "If that write is required, retry with unsandboxed=true (requires user approval)."
    else
      ""
    end
  end
end
