defmodule Handbean.Agent.Tool.BrowserSequenceExecutorTest do
  use Handbean.DataCase, async: false

  alias Handbean.Agent.{Config, State}
  alias Handbean.Agent.Tool.Executor
  alias Handbean.Agent.TranscriptPersistence.Entry
  alias Handbean.Tool.Builtin.Browser

  import Handbean.Agent.Tool.ExecutorTestSupport, only: [ensure_registered: 1]

  test "a run deadline preserves the completed steps in the executor and transcript" do
    ensure_registered(Browser)
    parent = self()

    runner = fn argv, opts ->
      send(parent, {:browser_command, argv})

      if "click" in argv do
        receive do
        after
          opts[:timeout_ms] ->
            {:ok, %{stdout: "", stderr: "", exit_code: 124, timed_out: true}}
        end
      else
        {:ok, %{stdout: ~s({"text":"earlier-result"}), stderr: "", exit_code: 0}}
      end
    end

    context = %{
      run_deadline: System.monotonic_time(:millisecond) + 2_000,
      browser_runner: runner,
      browser_executable: "/usr/bin/agent-browser",
      browser_cdp_url: nil,
      browser_session_name: "sequence-test"
    }

    state = State.init(%Config{working_directory: File.cwd!(), context: context}, "Inspect")

    call = %{
      id: "sequence-timeout",
      name: "browser",
      input: %{"args" => ["snapshot"], "then" => [["click", "@e1"], ["snapshot"]]}
    }

    assert {:ok, _, [block]} = Executor.execute_all_with_details([call], state)
    assert block.is_error
    assert block.content =~ "earlier-result"
    assert block.details.completed_steps == 1
    assert block.details.failed_step == 2
    assert block.details.unstarted_steps == 1
    assert block.details.timed_out
    assert_received {:browser_command, _}
    assert_received {:browser_command, _}
    refute_received {:browser_command, _}

    payload = %{
      tool: "browser",
      tool_use_id: call.id,
      details: block.details,
      output: block.content,
      error: block.content
    }

    {entry, _, _, _} = Entry.tool_end("browser-sequence-test", payload, [], 1)
    assert entry["output"] =~ "earlier-result"
    assert entry["details"]["completed_steps"] == 1
    assert entry["details"]["failed_step"] == 2
    assert entry["details"]["timed_out"] == true
  end
end
