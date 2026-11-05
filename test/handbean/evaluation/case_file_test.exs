defmodule Handbean.Evaluation.CaseFileTest do
  use ExUnit.Case, async: true

  alias Handbean.Evaluation.CaseFile

  @fixture Path.expand("../../../priv/evals/summary_agent_cases.json", __DIR__)

  test "loads the bounded summary and agent corpus" do
    assert {:ok, cases} = CaseFile.load(@fixture)
    assert length(cases) == 6

    assert %{kind: :summary, rounds: [_, _]} =
             Enum.find(cases, &(&1.id == "summary_continuous_compaction"))

    assert %{kind: :agent, steer: steer, tools: []} =
             Enum.find(cases, &(&1.id == "agent_midrun_steer"))

    assert steer =~ "NEW-STEER-4408"
  end

  test "loads from a cold no-start Mix subprocess" do
    script =
      "{:ok, cases} = Handbean.Evaluation.CaseFile.load(#{inspect(@fixture)}); IO.puts(length(cases))"

    {output, status} =
      System.cmd("mix", ["run", "--no-start", "-e", script],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output |> String.split() |> List.last() == "6"
  end

  test "rejects unknown fields instead of silently changing a case" do
    path = Path.join(System.tmp_dir!(), "eval-case-#{System.unique_integer([:positive])}.json")

    body = %{
      "schema_version" => 1,
      "cases" => [
        %{
          "id" => "bad_case",
          "description" => "bad",
          "kind" => "agent",
          "prompt" => "hello",
          "tools" => [],
          "probes" => [
            %{
              "id" => "answer",
              "kind" => "exact",
              "target" => "assistant",
              "text" => "hello"
            }
          ],
          "budegt" => 99
        }
      ]
    }

    File.write!(path, Handbean.JSON.encode!(body))
    on_exit(fn -> File.rm(path) end)

    assert {:error, {:invalid_case, 0, {:unknown_fields, ["budegt"]}}} = CaseFile.load(path)
  end
end
