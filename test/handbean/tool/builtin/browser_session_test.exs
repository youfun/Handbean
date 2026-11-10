defmodule Handbean.Tool.Builtin.BrowserSessionTest do
  @moduledoc """
  Tests that the browser tool injects the OTP-managed session name.
  """

  use ExUnit.Case, async: false

  alias Handbean.Browser.{Registry, Session, Supervisor}
  alias Handbean.Tool.Builtin.Browser

  setup_all do
    unless Process.whereis(Registry) do
      {:ok, _} = Registry.start_link()
    end

    unless Process.whereis(Supervisor) do
      {:ok, _} = Supervisor.start_link()
    end

    :ok
  end

  setup do
    conversation_id = "conv-tool-#{System.unique_integer([:positive])}"
    on_exit(fn -> Supervisor.stop_session(conversation_id) end)
    %{conversation_id: conversation_id}
  end

  test "auto mode injects the managed --session", %{conversation_id: conversation_id} do
    {:ok, %{name: name}} = Session.ensure(conversation_id, "auto")
    test_pid = self()

    runner = fn argv, _opts ->
      send(test_pid, {:argv, argv})
      {:ok, %{stdout: ~s({"text":"ok"}), stderr: "", exit_code: 0, timed_out: false}}
    end

    assert {:ok, "ok", _} =
             Browser.execute(
               %{"args" => ["snapshot", "-i"], "session_mode" => "auto"},
               %{
                 conversation_id: conversation_id,
                 browser_runner: runner,
                 browser_executable: "/usr/bin/agent-browser"
               }
             )

    assert_received {:argv, argv}
    assert ["--json", "--session", ^name, "--screenshot-dir", dir, "snapshot", "-i"] = argv
    assert dir =~ conversation_id
  end

  test "fresh rotates only once for a sequence even after stateless inspection", %{
    conversation_id: conversation_id
  } do
    owner = self()
    closer = fn name -> send(owner, {:closed, name}) end
    {:ok, %{name: old_name}} = Session.ensure(conversation_id, "auto", closer: closer)

    runner = fn argv, _opts ->
      send(owner, {:sequence_argv, argv})
      {:ok, %{stdout: ~s({"text":"ok"}), stderr: "", exit_code: 0, timed_out: false}}
    end

    assert {:ok, _, %{completed_steps: 3}} =
             Browser.execute(
               %{
                 "args" => ["--version"],
                 "then" => [["open", "https://example.com"], ["snapshot", "-i"]],
                 "session_mode" => "fresh"
               },
               %{
                 conversation_id: conversation_id,
                 browser_runner: runner,
                 browser_executable: "/usr/bin/agent-browser",
                 browser_cdp_url: nil,
                 browser_session_closer: closer
               }
             )

    assert_received {:closed, ^old_name}
    assert_received {:sequence_argv, ["--version"]}
    assert_received {:sequence_argv, ["--json", "--session", new_name | _]}
    assert_received {:sequence_argv, ["--json", "--session", ^new_name | _]}
    refute new_name == old_name
    refute_received {:closed, ^new_name}
  end

  test "an expired fresh checkout does not rotate the session after cleanup finishes", %{
    conversation_id: conversation_id
  } do
    owner = self()
    cleanup_count = :atomics.new(1, [])

    closer = fn name ->
      if :atomics.add_get(cleanup_count, 1, 1) == 1 do
        send(owner, {:cleanup_started, name, self()})

        receive do
          :finish_cleanup -> :ok
        after
          1_000 -> :ok
        end
      end
    end

    {:ok, %{name: old_name}} = Session.ensure(conversation_id, "auto", closer: closer)
    deadline = System.monotonic_time(:millisecond) + 50

    task =
      Task.async(fn ->
        Session.ensure(conversation_id, "fresh", closer: closer, deadline_ms: deadline)
      end)

    assert_receive {:cleanup_started, ^old_name, session_pid}, 1_000
    Process.send_after(self(), :deadline_passed, 80)
    assert_receive :deadline_passed, 1_000
    send(session_pid, :finish_cleanup)
    assert {:error, :deadline} = Task.await(task)
    assert {:ok, %{name: ^old_name}} = Session.ensure(conversation_id, "auto")
  end

  test "inspection does not consume the managed session", %{conversation_id: conversation_id} do
    runner = fn argv, _opts ->
      send(self(), {:argv, argv})
      {:ok, %{stdout: "agent-browser 0.1\n", stderr: "", exit_code: 0, timed_out: false}}
    end

    assert {:ok, content, _} =
             Browser.execute(
               %{"args" => ["--version"]},
               %{
                 conversation_id: conversation_id,
                 browser_runner: runner,
                 browser_executable: "/usr/bin/agent-browser"
               }
             )

    assert content =~ "agent-browser"
    assert_received {:argv, ["--version"]}
    assert {:error, :not_found} = Registry.lookup(conversation_id, "default")
  end
end
