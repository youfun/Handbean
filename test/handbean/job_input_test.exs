defmodule Handbean.JobInputTest do
  use ExUnit.Case, async: false

  alias Handbean.Jobs
  alias Handbean.Jobs.{Cleaner, Server}
  alias Handbean.Tool.Builtin.{Bash, JobWrite}

  @moduletag :unix_jobs
  @moduletag :tmp_dir

  setup %{tmp_dir: workspace} do
    unless Process.whereis(Cleaner), do: start_supervised!(Cleaner)
    unless Process.whereis(Server), do: start_supervised!(Server)

    runner = spawn(fn -> receive do: (:stop -> :ok) end)
    id = Integer.to_string(System.unique_integer([:positive]))

    context = %{
      conversation_id: "job-input-#{id}",
      run_id: "run-#{id}",
      working_directory: workspace,
      tool_timeout: 10_000,
      tool_call_id: "launch"
    }

    assert :ok = Jobs.open_run(context, runner)

    on_exit(fn ->
      Jobs.close_run(context, :cancelled)
      send(runner, :stop)
    end)

    %{context: context, runner: runner}
  end

  test "one Bash process handles successive prompts, literal input and incremental output", %{
    context: context
  } do
    command =
      "printf 'name?'; IFS= read -r name; printf 'hello %s; answer?' \"$name\"; " <>
        "IFS= read -r answer; printf '%s' \"$answer\" > answer.txt; printf 'saved'"

    assert {:ok, _, %{job: job}} =
             Bash.execute(%{"command" => command, "job" => true}, context)

    assert job.output == "name?"
    assert job.input_supported
    assert {:ok, _, %{job: first}} = write(job, "你好\n", "first", context)
    assert first.output == "hello 你好; answer?"
    assert first.input_receipt == %{call_id: "first", bytes: 7, accepted: true, duplicate: false}

    literal = "$(printf injected); literal"
    assert {:ok, _, %{job: second}} = write(first, literal <> "\n", "second", context)
    final = finish(second, context)
    assert final.state == :completed
    assert final.exit_code == 0
    assert final.output == "saved"
    assert File.read!(Path.join(context.working_directory, "answer.txt")) == literal
    assert {:ok, %{output: ""}} = Jobs.status(job.job_id, final.cursor, 0, context)
  end

  test "empty input only waits and preserves the same job", %{context: context} do
    job = launch("read -r answer; printf '%s' \"$answer\"", context)
    waiting = Task.async(fn -> write(job, "", "poll", context, 5_000) end)
    assert Task.yield(waiting, 50) == nil
    assert {:ok, _, %{job: sent}} = write(job, "ready\n", "answer", context, 0)
    assert sent.input_receipt.accepted
    assert {:ok, _, %{job: observed}} = Task.await(waiting, 5_000)
    assert observed.output == "ready"
    refute Map.has_key?(observed, :input_receipt)
    assert finish(observed, context).state == :completed
  end

  test "replaying input never delivers it twice, even after completion", %{context: context} do
    job =
      launch(
        "read -r first; printf 'next'; read -r second; printf '%s/%s' \"$first\" \"$second\"",
        context
      )

    assert {:ok, _, %{job: first}} = write(job, "one\n", "one", context)
    assert first.output == "next"
    assert {:ok, _, %{job: duplicate}} = write(first, "one\n", "one", context, 0)
    assert duplicate.input_receipt.duplicate
    assert duplicate.output == ""

    assert {:error, "Input call ID already used with different input"} =
             write(first, "changed\n", "one", context)

    assert {:ok, _, %{job: second}} = write(first, "two\n", "two", context)
    final = finish(second, context)
    assert final.output == "one/two"
    assert final.state == :completed
    assert {:ok, _, %{job: repeated}} = write(final, "two\n", "two", context, 0)
    assert repeated.input_receipt.duplicate
    assert repeated.output == ""
    assert {:error, _} = write(final, "new\n", "new", context)
  end

  test "a lost write response leaves an inspectable receipt and safe retry", %{context: context} do
    job = launch("read -r first; read -r second; printf '%s/%s' \"$first\" \"$second\"", context)
    server = Process.whereis(Server)
    :erlang.trace(server, true, [:receive])
    on_exit(fn -> if Process.alive?(server), do: :erlang.trace(server, false, [:receive]) end)

    caller = spawn(fn -> write(job, "one\n", "lost", context, 5_000) end)
    on_exit(fn -> Process.exit(caller, :kill) end)

    assert_receive {:trace, ^server, :receive, {:"$gen_call", _, {:write, _, _, "lost", _, _}}},
                   5_000

    assert {:ok, %{last_input: %{call_id: "lost", accepted: true}}} =
             Jobs.status(job.job_id, job.cursor, 0, context)

    monitor = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    assert {:ok, _, %{job: replay}} = write(job, "one\n", "lost", context, 0)
    assert replay.input_receipt.duplicate
    assert {:ok, _, %{job: final}} = write(job, "two\n", "second", context)
    assert finish(final, context).output == "one/two"
  end

  test "input requires the original conversation, workspace and active run", %{context: context} do
    job = launch("read -r answer; printf '%s' \"$answer\"", context)

    for outsider <- [
          %{context | conversation_id: "other"},
          %{context | working_directory: Path.dirname(context.working_directory)},
          %{context | run_id: "other-run"}
        ] do
      assert {:error, _} = write(job, "forbidden\n", "outside", outsider)
    end

    assert {:ok, _, %{job: accepted}} = write(job, "allowed\n", "inside", context)
    assert finish(accepted, context).output == "allowed"
  end

  test "cancellation and run closure prevent further input", %{context: context} do
    first = launch("read -r answer", context)
    assert {:ok, _} = Jobs.cancel(first.job_id, context)
    assert {:error, _} = write(first, "late\n", "late", context)
    assert finish(first, context).state == :cancelled

    second = launch("read -r answer", %{context | tool_call_id: "second-launch"})
    assert :ok = Jobs.close_run(context, :completed)
    assert {:error, _} = write(second, "late\n", "closed", context)
    assert finish(second, context).state == :cancelled
  end

  test "BEAM jobs reject stdin and invalid arguments never send bytes", %{context: context} do
    assert {:ok, beam} =
             Jobs.start_beam(:script, fn _ -> {:ok, "done"} end, 30_000, 1_000, context)

    refute beam.input_supported
    assert {:error, "BEAM jobs do not accept stdin"} = write(beam, "bad", "beam", context)

    job = launch("read -r answer; printf '%s' \"$answer\"", %{context | tool_call_id: "shell"})

    for input <- [nil, 123, String.duplicate("x", 16_385)] do
      assert {:error, _} = write(job, input, "invalid", context)
    end

    assert {:error, _} = Jobs.write(job.job_id, "bad\n", -1, 0, context)
    assert {:error, _} = Jobs.write(job.job_id, "bad\n", 0, -1, context)
    assert {:error, _} = Jobs.write(job.job_id, "bad\n", 0, 0, Map.delete(context, :tool_call_id))
    assert {:ok, _, %{job: final}} = write(job, "only\n", "valid", context)
    assert finish(final, context).output == "only"
  end

  test "sensitive path prechecks apply to input even when called directly", %{context: context} do
    job = launch("read -r answer; printf '%s' \"$answer\"", context)
    sensitive = "cat .e" <> "nv\n"
    assert {:error, _} = write(job, sensitive, "blocked", context)
    assert {:ok, _, %{job: final}} = write(job, "safe\n", "safe", context)
    assert finish(final, context).output == "safe"
  end

  test "an input call ID cannot be replayed against another process", %{context: context} do
    first = launch("read -r a; read -r b", context)
    second = launch("read -r a", %{context | tool_call_id: "second"})
    assert {:ok, _, _} = write(first, "one\n", "unique", context, 0)

    assert {:error, "Input call ID already used for another job"} =
             write(second, "one\n", "unique", context, 0)
  end

  test "a process that does not read stdin cannot block job queries or cancellation", %{
    context: context
  } do
    job = launch("mkfifo gate; printf ready; read -r gate < gate", context)
    assert job.output == "ready"
    input = String.duplicate("x", 16_384)

    outcome =
      Enum.reduce_while(1..128, nil, fn n, _ ->
        case write(job, input, "pressure-#{n}", context, 0) do
          {:ok, _, _} -> {:cont, nil}
          {:error, reason} -> {:halt, reason}
        end
      end)

    assert outcome == "Job stdin is busy; input was not accepted"
    assert {:ok, %{state: :running}} = Jobs.status(job.job_id, job.cursor, 0, context)
    assert {:ok, _} = Jobs.cancel(job.job_id, context)
    assert finish(job, context).state == :cancelled
  end

  test "receipt capacity fails closed without evicting previously accepted input", %{
    context: context
  } do
    job = launch("while IFS= read -r value; do [ \"$value\" = quit ] && break; done", context)

    for n <- 1..256 do
      assert {:ok, _, _} = write(job, "value\n", "input-#{n}", context, 0)
    end

    assert {:error, "Job input receipt capacity exhausted; input was not sent"} =
             write(job, "quit\n", "overflow", context, 0)

    assert {:ok, _, %{job: duplicate}} = write(job, "value\n", "input-1", context, 0)
    assert duplicate.input_receipt.duplicate
    assert {:ok, _} = Jobs.cancel(job.job_id, context)
    assert finish(job, context).state == :cancelled
  end

  defp launch(command, context) do
    assert {:ok, job} = Jobs.start(command, context.working_directory, 30_000, 1_000, context)
    job
  end

  defp write(job, input, call_id, context, wait_ms \\ 1_000) do
    JobWrite.execute(
      %{"job_id" => job.job_id, "input" => input, "cursor" => job.cursor, "wait_ms" => wait_ms},
      %{context | tool_call_id: call_id}
    )
  end

  defp finish(job, context, remaining \\ 20)
  defp finish(job, _, _) when job.state in [:completed, :failed, :cancelled, :timed_out], do: job
  defp finish(_, _, 0), do: flunk("job did not finish")

  defp finish(job, context, remaining) do
    assert {:ok, next} = Jobs.status(job.job_id, job.cursor, 5_000, context)
    finish(%{next | output: job.output <> next.output}, context, remaining - 1)
  end
end
