defmodule Handbean.Tool.Builtin.JobWrite do
  @moduledoc "Continue a managed Bash process through its existing stdin and output cursor."
  @behaviour Handbean.Agent.Tool

  @impl true
  def name, do: "job_write"

  @impl true
  def description do
    "Send input to the existing stdin pipe of a Bash job, then wait for incremental output. " <>
      "Start it once with bash(job=true); reuse its job_id and returned cursor. " <>
      "An omitted or empty input only reads/waits, like job_status. Nonempty input is an " <>
      "execution action subject to approval and must belong to this active run. " <>
      "Include a newline when answering a line-based prompt. Input is literal bytes, not a " <>
      "new shell command. This is a pipe, not a PTY: no terminal key handling or EOF control; " <>
      "use job_cancel to stop. BEAM jobs do not accept input. " <>
      "An input_receipt confirms acceptance by the transport, not consumption by the program. " <>
      "If delivery is uncertain, inspect job_status and last_input; do not resend with a new " <>
      "call ID. Waits return early for output, completion or user messages without restarting " <>
      "the process. Finish or cancel the job before ending the run."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        job_id: %{type: "string", description: "Existing Bash job ID from this run"},
        input: %{
          type: "string",
          default: "",
          description: "Literal stdin input, at most 16384 UTF-8 bytes; empty means read/wait"
        },
        cursor: %{type: "integer", minimum: 0, default: 0},
        wait_ms: %{
          type: "integer",
          minimum: 0,
          maximum: 30_000,
          default: 1_000,
          description: "Wait for output, capped at 30s and half the tool timeout"
        }
      },
      required: ["job_id"]
    }
  end

  @impl true
  def concurrent?, do: false

  @impl true
  def max_result_chars, do: 105_000

  @impl true
  def execute(input, context) do
    Handbean.Jobs.write(
      input["job_id"],
      Map.get(input, "input", ""),
      Map.get(input, "cursor", 0),
      Map.get(input, "wait_ms", 1_000),
      context
    )
    |> Handbean.Jobs.format()
  end
end
