defmodule Handbean.Tool.Builtin.SendMessageTest do
  use ExUnit.Case, async: true

  alias Handbean.Agent.Config
  alias Handbean.Tool.Builtin.SendMessage

  test "rejects blank, oversized and nontext messages before any side effect" do
    for message <- [nil, "", " \n\t", 42, %{}, String.duplicate("a", 32_001)] do
      assert {:error, _, %{code: :invalid_input, side_effect: :not_started}} =
               SendMessage.execute(%{"message" => message}, %{})
    end
  end

  test "requires the originating run instead of accepting a target from model input" do
    assert {:error, _, %{code: :run_not_active, side_effect: :not_started}} =
             SendMessage.execute(%{"message" => "hello", "conversation_id" => "target"}, %{})
  end

  test "current-chat speech is available in prompt mode while explicit restrictions still apply" do
    alias Handbean.Permissions.ToolPolicy
    call = %{name: "send_message", input: %{"message" => "I will check"}}
    policy = %ToolPolicy{default_mode: :prompt}
    assert ToolPolicy.decision(policy, call) == :auto
    assert ToolPolicy.decision(%{policy | deny: ["send_message"]}, call) == :deny

    assert ToolPolicy.decision(%{policy | per_tool: %{"send_message" => :prompt}}, call) ==
             :prompt

    assert ToolPolicy.decision(%{policy | default_mode: :deny}, call) == :deny
  end

  test "guidance follows tool availability" do
    opts = [system_prompt: "base", builtin_memory_enabled: false]

    assert Config.from_opts(Keyword.put(opts, :tools, [SendMessage])).system_prompt =~
             "## Messages while working"

    refute Config.from_opts(Keyword.put(opts, :tools, [])).system_prompt =~
             "## Messages while working"

    refute Config.from_opts(Keyword.merge(opts, tools: [SendMessage], allowed_tools: [])).system_prompt =~
             "## Messages while working"
  end
end
