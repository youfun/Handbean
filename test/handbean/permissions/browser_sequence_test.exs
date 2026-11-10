defmodule Handbean.Permissions.BrowserSequenceTest do
  use ExUnit.Case, async: false

  alias Handbean.Permissions.{Matcher, Remember, ToolPolicy}
  alias Handbean.Tool.Builtin.Browser

  setup do
    previous = Application.get_env(:handbean, :host)
    fixed = :persistent_term.get({Browser, :backend}, :unfixed)
    Browser.release_backend!()
    Handbean.Host.put!(%{browser_backend: :cli})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:handbean, :host, previous),
        else: Application.delete_env(:handbean, :host)

      if fixed == :unfixed do
        Browser.release_backend!()
      else
        :persistent_term.put({Browser, :backend}, fixed)
      end
    end)
  end

  defp call(input), do: %{name: "browser", input: input}

  test "every step observes deny rules, hard denials, and sensitive path rules" do
    deny_snapshot =
      ToolPolicy.from_settings(%{
        "tools" => %{"default_mode" => "auto", "deny" => ["browser(snapshot:*)"]}
      })

    assert ToolPolicy.decision(
             deny_snapshot,
             call(%{"args" => ["open", "https://example.com"], "then" => [["snapshot"]]})
           ) == :deny

    yolo = ToolPolicy.from_settings(%{"tools" => %{"default_mode" => "yolo"}})

    for later <- [
          ["open", "file:///etc/passwd"],
          ["upload", "@e1", "~/.ssh/id_rsa"],
          ["batch", "snapshot"]
        ] do
      assert ToolPolicy.decision(
               yolo,
               call(%{"args" => ["snapshot"], "then" => [later]})
             ) == :deny
    end
  end

  test "a grant for the first command does not release a different later command" do
    policy =
      ToolPolicy.from_settings(%{"tools" => %{"default_mode" => "prompt"}}, %{}, [
        "browser(snapshot:*)"
      ])

    assert ToolPolicy.decision(
             policy,
             call(%{"args" => ["snapshot"], "then" => [["eval", "document.title"]]})
           ) == :prompt
  end

  test "remembered approval covers only the exact ordered sequence and options" do
    input = %{
      "args" => ["snapshot"],
      "then" => [["eval", "document.title"]],
      "session_mode" => "fresh"
    }

    pattern = Remember.pattern(call(input))
    assert pattern =~ ~r/^browser\(sequence:[0-9a-f]{64}\)$/
    assert Matcher.match?(pattern, call(input))
    refute Matcher.match?(pattern, call(%{"args" => ["snapshot"]}))

    policy = ToolPolicy.from_settings(%{"tools" => %{"default_mode" => "prompt"}}, %{}, [pattern])
    assert ToolPolicy.decision(policy, call(input)) == :auto

    for changed <- [
          put_in(input, ["then"], [["eval", "document.cookie"]]),
          put_in(input, ["then"], [["eval", "document.title"], ["snapshot"]]),
          put_in(input, ["session_mode"], "auto"),
          %{
            "args" => ["eval", "document.title"],
            "then" => [["snapshot"]],
            "session_mode" => "fresh"
          }
        ] do
      refute Matcher.match?(pattern, call(changed))
      assert ToolPolicy.decision(policy, call(changed)) == :prompt
    end

    per_tool_prompt =
      ToolPolicy.from_settings(
        %{"tools" => %{"default_mode" => "auto", "per_tool" => %{"browser" => "prompt"}}},
        %{},
        [pattern]
      )

    assert ToolPolicy.decision(per_tool_prompt, call(input)) == :prompt
  end

  test "human and automatic approval can inspect the complete bounded sequence" do
    input = %{
      "args" => ["fill", "@e1", String.duplicate("a", 3_000)],
      "then" => [["eval", "document.title /* final-review-marker */"]]
    }

    request = %{tool_call_id: "seq", tool_name: "browser", arguments: input}
    prompt = Handbean.Permissions.AutoReview.build_prompt([], [request], nil)
    shown = HandbeanWeb.WorkspaceLive.Approval.format_arguments(input)

    assert prompt =~ "final-review-marker"
    assert shown =~ "final-review-marker"
    assert shown =~ String.duplicate("a", 3_000)
  end

  test "oversized and unknown sequence inputs are denied before review" do
    policy = ToolPolicy.from_settings(%{"tools" => %{"default_mode" => "yolo"}})

    for input <- [
          %{"args" => ["fill", "@e1", String.duplicate("a", 16_000)], "then" => [["snapshot"]]},
          %{"args" => ["snapshot"], "then" => [["snapshot"]], "unknown" => "hidden"}
        ] do
      assert ToolPolicy.decision(policy, call(input)) == :deny
    end
  end

  test "malformed trailing commands cannot be authorized by a remembered family" do
    policy =
      ToolPolicy.from_settings(%{"tools" => %{"default_mode" => "auto"}}, %{}, ["browser"])

    for input <- [
          %{"args" => ["snapshot"], "then" => []},
          %{"args" => ["snapshot"], "then" => [["snapshot", 1]]},
          %{"args" => ["snapshot"], "then" => [["snapshot"]], then: [["eval", "1"]]}
        ] do
      assert ToolPolicy.decision(policy, call(input)) == :deny
    end
  end
end
