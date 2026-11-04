defmodule Handbean.ArtifactsAuthorizationTest do
  use Handbean.ConversationsCase, async: false

  alias Handbean.Artifacts
  alias Handbean.Permissions.Boundary
  alias Handbean.Tool.Builtin.{ListArtifacts, ReadArtifact, WriteArtifact}

  test "invocation grants apply only to the exact authorized read and free chats stay isolated",
       c do
    assert {:ok, _} =
             Artifacts.write(c.foreign, "private", %{title: "P", content: "x"}, nil, "user")

    call = %{id: "call-1", name: "list_artifacts", input: %{"conversation" => c.foreign}}
    requirement = Boundary.requirement(call, c.context)
    grant = Boundary.grant(call, c.context, requirement, :approved)

    context =
      c.context
      |> Map.put(:tool_execution_grants, %{"call-1" => grant})
      |> Boundary.invocation_context(call)

    assert {:ok, _} = ListArtifacts.execute(call.input, context)
    altered = %{call | input: %{"conversation" => c.target}}

    refute Map.has_key?(
             Boundary.invocation_context(
               Map.put(c.context, :tool_execution_grants, %{"call-1" => grant}),
               altered
             ),
             :boundary_grant
           )

    assert {:ok, %{"id" => free_id}} = Handbean.ConversationStore.create_free(title: "Free")

    assert {:error, "not_accessible"} =
             ListArtifacts.execute(
               %{"conversation" => free_id},
               Map.put(c.context, :approval_mode, :yolo)
             )

    for invalid <- [nil, "", 123, %{}] do
      assert {:error, _} = ListArtifacts.execute(%{"conversation" => invalid}, c.context)
    end

    free_context = %{conversation_id: free_id, chat_scope: :free}

    assert {:error, "not_accessible"} =
             ListArtifacts.execute(%{"conversation" => c.target}, free_context)
  end

  test "project reads use conversation boundary and internal sessions remain hidden", c do
    assert {:ok, target_doc} =
             Artifacts.write(c.target, "target", %{title: "Target", content: "ok"}, nil, "user")

    assert {:ok, _} =
             Artifacts.write(
               c.foreign,
               "foreign",
               %{title: "Foreign", content: "secret"},
               nil,
               "user"
             )

    assert {:ok, _} =
             ReadArtifact.execute(
               %{"conversation" => c.target, "artifact" => target_doc.id},
               c.context
             )

    assert {:error, "not_accessible"} =
             ListArtifacts.execute(%{"conversation" => c.foreign}, c.context)

    assert %{resource: %{kind: :conversation, id: foreign}, operation: :read} =
             Boundary.requirement(
               %{name: "list_artifacts", input: %{"conversation" => c.foreign}},
               c.context
             )

    assert foreign == c.foreign

    assert {:ok, _} =
             ListArtifacts.execute(
               %{"conversation" => c.foreign},
               Map.put(c.context, :approval_mode, :yolo)
             )

    assert {:error, "invalid_input"} =
             WriteArtifact.execute(
               %{"conversation" => c.target, "artifact" => "a", "title" => "A", "content" => "x"},
               c.context
             )

    assert {:ok, %{"id" => internal}} =
             Handbean.ConversationStore.create("ws", visibility: "internal", title: "Internal")

    assert {:ok, _} =
             Artifacts.write(internal, "private", %{title: "P", content: "hidden"}, nil, "user")

    assert {:error, "not_accessible"} =
             ListArtifacts.execute(
               %{"conversation" => internal},
               Map.put(c.context, :approval_mode, :yolo)
             )
  end

  test "authorized delegated internal child can list and read parent artifacts but cannot write",
       c do
    alias Handbean.Tool.Builtin.EditArtifact

    assert {:ok, goal} =
             Artifacts.write(
               c.source,
               "goal",
               %{title: "Goal", content: "- [ ] verify advisor read access\n"},
               nil,
               "user"
             )

    assert {:ok, %{"id" => child_id}} =
             Handbean.ConversationStore.create("ws",
               visibility: "internal",
               parent_conversation_id: c.source,
               parent_run_id: "parent-run-1",
               title: "Advisor review"
             )

    assert {:ok, _} =
             Registry.register(Handbean.AgentRunRegistry, c.source, %{
               run_id: "parent-run-1",
               active?: true
             })

    child_context = %{
      conversation_id: child_id,
      workspace_id: "ws",
      run_id: "child-run-1",
      delegated_read_only: true,
      delegation_parent: %{
        conversation_id: c.source,
        run_id: "parent-run-1",
        runner_pid: self(),
        mode: :sync,
        child_id: child_id
      }
    }

    assert {:ok, list_json} = ListArtifacts.execute(%{}, child_context)

    assert {:ok, %{"artifacts" => [%{"id" => listed_id, "slug" => "goal"}]}} =
             Handbean.JSON.decode(list_json)

    assert listed_id == goal.id

    assert {:ok, read_json} = ReadArtifact.execute(%{"artifact" => "goal"}, child_context)

    assert {:ok, %{"id" => read_id, "content" => "- [ ] verify advisor read access\n"}} =
             Handbean.JSON.decode(read_json)

    assert read_id == goal.id

    assert {:error, "not_accessible"} =
             ListArtifacts.execute(%{"conversation" => child_id}, child_context)

    assert {:error, "not_accessible"} =
             WriteArtifact.execute(
               %{"artifact" => "tamper", "title" => "Tamper", "content" => "no"},
               Map.delete(child_context, :delegated_read_only)
             )

    assert {:error, "not_accessible"} =
             EditArtifact.execute(
               %{
                 "artifact" => "goal",
                 "old_string" => "verify",
                 "new_string" => "tamper",
                 "expected_revision" => 1
               },
               Map.delete(child_context, :delegated_read_only)
             )

    dead_runner = spawn(fn -> :ok end)
    ref = Process.monitor(dead_runner)
    assert_receive {:DOWN, ^ref, :process, ^dead_runner, _}

    expired_context = put_in(child_context, [:delegation_parent, :runner_pid], dead_runner)
    assert {:error, "not_accessible"} = ListArtifacts.execute(%{}, expired_context)
  end
end
