defmodule Handbean.E2E.JobInputTest do
  use Handbean.DataCase, async: false

  alias Handbean.Agent.Coordinator
  alias Handbean.PubSub.Session
  alias Handbean.TestSupport.E2EHarness
  alias Handbean.Tool.Builtin.{Bash, JobStatus, JobWrite}

  @moduletag :e2e
  @moduletag :unix_jobs
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    previous_host = Application.get_env(:handbean, :host)
    previous_models = System.get_env("HANDBEAN_MODELS_FILE")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    models = Path.join(root, "models.json")

    File.write!(
      models,
      Handbean.JSON.encode!(%{
        "providers" => %{
          "fake" => %{
            "baseUrl" => "http://127.0.0.1",
            "api" => "openai-chat-completions",
            "apiKey" => "sk-fake",
            "models" => [%{"id" => "fake-model", "name" => "Fake Model"}]
          }
        }
      })
    )

    System.put_env("HANDBEAN_MODELS_FILE", models)
    Handbean.Host.put!(Map.put(previous_host || %{}, :data_dir, Path.join(root, "data")))

    on_exit(fn ->
      if previous_host,
        do: Application.put_env(:handbean, :host, previous_host),
        else: Application.delete_env(:handbean, :host)

      if previous_models,
        do: System.put_env("HANDBEAN_MODELS_FILE", previous_models),
        else: System.delete_env("HANDBEAN_MODELS_FILE")
    end)

    %{workspace: workspace}
  end

  test "the Agent persists input receipts and completes a multi-prompt process once", %{
    workspace: workspace
  } do
    {:ok, conversation} =
      Handbean.ConversationStore.create("job-input-e2e", checkout_path: workspace)

    id = conversation["id"]
    assert {:ok, _} = Handbean.Permissions.ConversationMode.update(id, :yolo)
    :ok = Session.subscribe(id)
    on_exit(fn -> E2EHarness.cancel!(id) end)

    command =
      "printf 'name?'; read -r name; printf 'confirm?'; read -r confirm; " <>
        "printf '%s/%s' \"$name\" \"$confirm\" > answer.txt; printf 'saved'"

    script = fn messages, _tools ->
      results = Enum.filter(messages, &(&1.role == :tool_result))

      job =
        case List.last(results) do
          nil ->
            nil

          result ->
            [header | _] = String.split(hd(result.content).content, "\n")
            Handbean.JSON.decode!(header)
        end

      case length(results) do
        0 ->
          {:tools, [%{name: "bash", input: %{"command" => command, "job" => true}}]}

        1 ->
          {:tools,
           [
             %{
               name: "job_write",
               input: %{
                 "job_id" => job["job_id"],
                 "cursor" => job["cursor"],
                 "input" => "Handbean\n"
               }
             }
           ]}

        2 ->
          {:tools,
           [
             %{
               name: "job_write",
               input: %{"job_id" => job["job_id"], "cursor" => job["cursor"], "input" => "yes\n"}
             }
           ]}

        _ ->
          if job["state"] == "completed" do
            "Saved Handbean/yes."
          else
            {:tools,
             [
               %{
                 name: "job_status",
                 input: %{
                   "job_id" => job["job_id"],
                   "cursor" => job["cursor"],
                   "wait_ms" => 5_000
                 }
               }
             ]}
          end
      end
    end

    assert {:ok, %{action: :started}} =
             Coordinator.add_message(id, "Complete the interactive command",
               workspace_path: workspace,
               working_directory: workspace,
               model: "fake-model",
               provider: Handbean.TestSupport.FakeProvider,
               provider_config: %{scenario: {:script, script}},
               tools: [Bash, JobStatus, JobWrite],
               source: :cli,
               streaming: false
             )

    assert %{status: status} = E2EHarness.await_run_end(id, 15_000)
    assert status in [:completed, "completed"]
    assert File.read!(Path.join(workspace, "answer.txt")) == "Handbean/yes"

    entries = E2EHarness.transcript(id)
    assert [launch] = Enum.filter(entries, &(&1["tool_name"] == "bash"))
    writes = Enum.filter(entries, &(&1["tool_name"] == "job_write"))
    assert Enum.map(writes, &get_in(&1, ["input", "input"])) == ["Handbean\n", "yes\n"]
    job_id = get_in(launch, ["details", "job", "job_id"])
    assert is_binary(job_id)

    for entry <- writes do
      assert entry["tool_status"] == "done"
      assert get_in(entry, ["input", "job_id"]) == job_id
      assert get_in(entry, ["details", "job", "input_receipt", "accepted"]) == true
      assert get_in(entry, ["details", "job", "input_receipt", "duplicate"]) == false
    end

    assert Enum.any?(entries, &(&1["content"] == "Saved Handbean/yes."))
  end
end
