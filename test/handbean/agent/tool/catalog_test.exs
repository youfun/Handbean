defmodule Handbean.Agent.Tool.CatalogTest do
  use ExUnit.Case, async: false

  alias Handbean.Agent.{Config, State}
  alias Handbean.Agent.Tool.Catalog

  setup do
    Enum.each([Handbean.Tool.Builtin.Read, Handbean.Tool.Builtin.Write], fn module ->
      :ok = Handbean.Tool.Registry.register(module)
    end)

    :ok
  end

  test "host tool baseline stays compact without deferring everyday capabilities" do
    modules = Handbean.Tool.Registry.host_tool_modules()
    Enum.each(modules, &Handbean.Tool.Registry.register(&1, override: true))
    names = Enum.map(modules, & &1.name())

    config = %Config{
      provider: Handbean.Agent.Provider.OpenAI,
      model: "baseline",
      context: %{},
      allowed_tools: names
    }

    defs = Catalog.active_defs(State.init(config, "baseline"), [])
    eager_names = Enum.map(defs, & &1.name)

    expected =
      names --
        ~w(advisor list_mcp_resources list_mcp_resource_templates read_mcp_resource get_conversation_trajectory search_conversations)

    assert Enum.sort(eager_names) == Enum.sort(expected)
    # Same JSON measurement as scripts/tool_baseline.exs; the original was 45,322 bytes.
    assert byte_size(Handbean.JSON.encode!(defs)) <= 34_000
  end

  test "explicit context opt-out hides both schemas without changing other declarations" do
    Enum.each(
      [Handbean.Tool.Builtin.ReadContext, Handbean.Tool.Builtin.EditContext],
      &Handbean.Tool.Registry.register/1
    )

    config = %Config{provider: Handbean.Agent.Provider.OpenAI, context: %{}}
    enabled = Catalog.active_defs(State.init(config, "task"), [])
    disabled = Catalog.active_defs(State.init(%{config | context_editing: false}, "task"), [])

    assert Enum.all?(
             ~w(read_context edit_context),
             &Enum.any?(enabled, fn defn -> defn.name == &1 end)
           )

    assert disabled == Enum.reject(enabled, &(&1.name in ~w(read_context edit_context)))
  end

  test "MCP resource declarations depend on effective config, without discovery" do
    modules = [
      Handbean.Tool.Builtin.ListMCPResources,
      Handbean.Tool.Builtin.ListMCPResourceTemplates,
      Handbean.Tool.Builtin.ReadMCPResource
    ]

    Enum.each(modules, &Handbean.Tool.Registry.register/1)
    resources = Enum.map(modules, & &1.name())
    state = State.init(%Config{provider: Handbean.Agent.Provider.OpenAI, context: %{}}, "hello")
    refute Handbean.MCP.Access.any_server?(%{})
    refute Enum.any?(Catalog.active_defs(state, []), &(&1.name in resources))

    root = Path.join(System.tmp_dir!(), "catalog-mcp-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    path = Path.join(root, "mcp.json")
    opts = [user_config_path: path, workspace_id: "allowed"]

    File.write!(
      path,
      Handbean.JSON.encode!(%{
        "mcpServers" => %{
          "resources" => %{
            "url" => "https://unreachable.invalid/mcp",
            "workspace_access" => %{"mode" => "selected", "workspace_ids" => ["allowed"]}
          }
        }
      })
    )

    assert Handbean.MCP.Access.any_server?(%{mcp_scope: opts})
    configured = %{state | config: %{state.config | context: %{mcp_scope: opts}}}
    names = Enum.map(Catalog.active_defs(configured, []), & &1.name)
    assert Enum.all?(resources, &(&1 in names))

    denied = Keyword.put(opts, :workspace_id, "denied")
    refute Handbean.MCP.Access.any_server?(%{mcp_scope: denied})
    File.write!(path, "{}")
    refute Handbean.MCP.Access.any_server?(%{mcp_scope: opts})
    refute Enum.any?(Catalog.active_defs(configured, []), &(&1.name in resources))
  end

  test "assembles the session active set for provider declaration" do
    session_id = "catalog-active-#{System.unique_integer([:positive])}"
    :ok = Handbean.Tool.Registry.set_active_for_session(session_id, ["read"])
    on_exit(fn -> Handbean.Tool.Registry.set_active_for_session(session_id, nil) end)

    state =
      State.init(
        %Config{
          provider: Handbean.TestSupport.FakeProvider,
          model: "fake",
          max_turns: 5,
          context: %{}
        },
        "hello"
      )

    names = state |> Catalog.active_defs(session_id: session_id) |> Enum.map(& &1.name)

    assert names == ["read"]
  end

  test "read-only delegated runs declare inspection tools only" do
    Enum.each(
      [Handbean.Tool.Builtin.Grep, Handbean.Tool.Builtin.WebFetch, Handbean.Tool.Builtin.Task],
      &Handbean.Tool.Registry.register/1
    )

    state =
      State.init(
        %Config{
          provider: Handbean.TestSupport.FakeProvider,
          model: "fake",
          max_turns: 5,
          context: %{delegated_read_only: true}
        },
        "inspect"
      )

    names = state |> Catalog.active_defs([]) |> Enum.map(& &1.name)

    assert "read" in names
    assert "grep" in names
    assert "web_fetch" in names
    refute "write" in names
    refute "task" in names
  end

  test "final turn retains the prefix and disables tool selection" do
    state =
      State.init(
        %Config{
          provider: Handbean.TestSupport.FakeProvider,
          model: "fake",
          max_turns: 1,
          context: %{}
        },
        "finish"
      )

    {provider_config, tool_defs} =
      Catalog.for_completion(state, [], %{system_prompt: "base prompt"})

    assert tool_defs == Catalog.active_defs(state, [])
    assert tool_defs != []
    assert provider_config.system_prompt == "base prompt"
    assert provider_config.tool_choice == "none"
    assert provider_config.final_turn?
  end

  test "unlimited turns retain the assembled tools and prompt" do
    state =
      State.init(
        %Config{
          provider: Handbean.TestSupport.FakeProvider,
          model: "fake",
          max_turns: nil,
          context: %{}
        },
        "continue"
      )

    {provider_config, tool_defs} =
      Catalog.for_completion(state, [], %{system_prompt: "base prompt"})

    assert tool_defs != []
    assert provider_config.system_prompt == "base prompt"
  end
end
