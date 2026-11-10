defmodule Handbean.Agent.Turn.BrowserSequenceEventsTest do
  use ExUnit.Case, async: true

  alias Handbean.Agent.Turn.Events

  test "public tool events redact cookies after global flags and trailing options" do
    call = %{
      id: "nested-cookie",
      name: "browser",
      input: %{
        "args" => ["snapshot"],
        "then" => [
          ["--headed", "cookies", "set", "sid", "opaque-value", "--domain", "example.com"]
        ]
      }
    }

    Events.emit_tool_starts([call], [on_event: &send(self(), &1)], 1)
    assert_received {:tool_start, %{input: input}}
    refute inspect(input) =~ "opaque-value"
  end

  test "public tool events redact sensitive argv in every browser step" do
    call = %{
      id: "browser-sequence",
      name: "browser",
      input: %{
        "args" => ["cookies", "set", "sid", "first-secret"],
        "then" => [
          ["storage", "local", "set", "key", "second-secret"],
          ["open", "https://example.com", "--headers", "third-secret"]
        ]
      }
    }

    Events.emit_tool_starts([call], [on_event: &send(self(), &1)], 1)

    assert_received {:tool_start, %{input: input}}
    assert input["args"] == ["cookies", "set", "sid", "[REDACTED]"]

    assert input["then"] == [
             ["storage", "local", "set", "key", "[REDACTED]"],
             ["open", "https://example.com", "--headers", "[REDACTED]"]
           ]
  end
end
