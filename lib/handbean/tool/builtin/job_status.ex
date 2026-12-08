defmodule Handbean.Tool.Builtin.JobStatus do
  @moduledoc "Scoped job queries and bounded recovery of handles whose launch reply was lost."
  @behaviour Handbean.Agent.Tool

  @impl true
  def name, do: "job_status"
  @impl true
  def description do
    "Query Bash/BEAM job state and bounded output; reuse the returned byte cursor. Omit job_id " <>
      "to recover this conversation/workspace's latest 32 handles. Wait up to wait_ms (max 30s/half " <>
      "tool timeout); yields on decodable output, terminal state or steering message " <>
      "(yielded_for:user_message, job continues). Answer steering, then continue unless redirected. " <>
      "Empty output alone is not a stall: inspect state, elapsed_ms, output_idle_ms, remaining_ms. " <>
      "For stdin use job_write with the same job_id/cursor; inspect last_input before retrying " <>
      "uncertain input, never with a new call ID. Use longer waits for quiet work, not bash sleep. " <>
      "Confirm completion before run end, which cancels unfinished jobs. Later runs can inspect " <>
      "retained results, not resume. cancelling with cleanup_error is unconfirmed termination."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        job_id: %{type: "string"},
        cursor: %{type: "integer", minimum: 0, default: 0},
        wait_ms: %{type: "integer", minimum: 0, maximum: 30_000, default: 1_000}
      }
    }
  end

  @impl true
  def concurrent?, do: true
  @impl true
  def max_result_chars, do: 105_000
  @impl true
  def execute(input, context) do
    job_id = if input["job_id"] == "", do: nil, else: input["job_id"]

    Handbean.Jobs.status(
      job_id,
      Map.get(input, "cursor", 0),
      Map.get(input, "wait_ms", 1_000),
      context
    )
    |> Handbean.Jobs.format()
  end
end
