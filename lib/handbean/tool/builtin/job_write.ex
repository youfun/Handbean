defmodule Handbean.Tool.Builtin.JobWrite do
  @moduledoc "Continue a managed Bash process through its existing stdin and output cursor."
  @behaviour Handbean.Agent.Tool

  @impl true
  def name, do: "job_write"

  @impl true
  def description do
    "Write Bash job stdin/read incremental output; launch once via bash(job=true), reuse job_id/cursor. " <>
      "Empty input only reads/waits; nonempty needs execution approval and this active run's job. " <>
      "Literal bytes, not shell commands; newline for line prompts. " <>
      "Pipes, not PTY: no terminal keys/EOF control; stop with job_cancel. BEAM jobs reject input. " <>
      "input_receipt means transport accepted, not program consumed. If uncertain, inspect " <>
      "job_status/last_input; never resend with a new call ID. Wait yields on output/completion/user " <>
      "messages without restarting. Finish/cancel before run end."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        job_id: %{type: "string", description: "This run's Bash job ID"},
        input: %{
          type: "string",
          default: "",
          description: "Stdin: max 16384 UTF-8 bytes; omit/empty to read/wait"
        },
        cursor: %{type: "integer", minimum: 0, default: 0},
        wait_ms: %{
          type: "integer",
          minimum: 0,
          maximum: 30_000,
          default: 1_000,
          description: "Output wait: max 30s/half tool timeout"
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
