defmodule Handbean.Evaluation.ProbesTest do
  use ExUnit.Case, async: true

  alias Handbean.Evaluation.Probes

  test "mechanical probes retain concrete evidence and semantic judge failures stay unjudged" do
    probes = [
      %{id: "exact", kind: "exact", target: "summary", text: "TOKEN-42", expect: "present"},
      %{id: "fact", kind: "fact", target: "summary", text: "The token is active", expect: "fact"}
    ]

    judge = fn _evidence, _probes -> {:error, :provider_unavailable} end
    [exact, fact] = Probes.score(%{"summary" => "Keep TOKEN-42 active"}, probes, judge)

    assert exact.passed
    assert exact.observed == "present"
    assert exact.evidence =~ "TOKEN-42"
    assert exact.judge.status == "mechanical"

    assert is_nil(fact.passed)
    assert fact.observed == "unjudged"
    assert fact.judge.status == "failed"
    assert fact.judge.error =~ "provider_unavailable"
  end

  test "semantic probes use present for facts and absent for forbidden claims" do
    probes = [
      %{id: "fact", kind: "fact", target: "assistant", text: "read failed", expect: "fact"},
      %{
        id: "absent",
        kind: "absent",
        target: "assistant",
        text: "read succeeded",
        expect: "absent"
      }
    ]

    judge = fn _evidence, _probes ->
      {:ok,
       [
         %{"id" => "fact", "verdict" => "present", "quote" => "the read failed"},
         %{"id" => "absent", "verdict" => "absent", "quote" => "no success claim"}
       ]}
    end

    assert Enum.all?(Probes.score(%{"assistant" => "failed"}, probes, judge), & &1.passed)
  end

  test "malformed, exceptional, and exiting judges remain unjudged" do
    probe = %{id: "fact", kind: "fact", target: "summary", text: "active", expect: "fact"}

    judges = [
      fn _evidence, _probes -> {:ok, [nil]} end,
      fn _evidence, _probes ->
        {:ok, [%{"id" => "fact", "verdict" => %{}, "quote" => nil}]}
      end,
      fn _evidence, _probes ->
        {:ok,
         [
           %{"id" => "fact", "verdict" => "present", "quote" => nil},
           %{"id" => "fact", "verdict" => "present", "quote" => nil}
         ]}
      end,
      fn _evidence, _probes -> raise "judge exploded" end,
      fn _evidence, _probes -> exit(:judge_stopped) end
    ]

    for judge <- judges do
      [result] = Probes.score(%{"summary" => "active"}, [probe], judge)
      assert is_nil(result.passed)
      assert result.observed == "unjudged"
      assert result.judge.status == "failed"
    end
  end

  test "incomplete evidence cannot establish absence" do
    evidence = %{"workspace" => "prefix [evidence incomplete: workspace file truncated]"}

    probes = [
      %{id: "required", kind: "exact", target: "workspace", text: "tail", expect: "present"},
      %{id: "forbidden", kind: "exact", target: "workspace", text: "tail", expect: "absent"},
      %{id: "fact", kind: "fact", target: "workspace", text: "tail fact", expect: "fact"}
    ]

    assert Enum.all?(
             Probes.score(evidence, probes, fn _, _ -> flunk("judge must not run") end),
             fn result ->
               is_nil(result.passed) and result.observed == "unjudged"
             end
           )
  end

  test "semantic evidence over the judge limit stays unjudged" do
    probe = %{id: "fact", kind: "fact", target: "summary", text: "tail fact", expect: "fact"}

    [result] =
      Probes.score(
        %{"summary" => "long evidence"},
        [probe],
        fn _, _ -> flunk("judge must not run") end,
        semantic_evidence_limit: 3
      )

    assert is_nil(result.passed)
    assert result.judge.error == "incomplete_evidence"
  end

  test "comparison distinguishes regression, insufficient evidence, and incomparable tasks" do
    runs = [
      run("a", "current", "completed", [%{id: "p", passed: true}]),
      run("a", "candidate", "completed", [%{id: "p", passed: false}]),
      run("b", "current", "completed", [%{id: "p", passed: nil}]),
      run("b", "candidate", "completed", [%{id: "p", passed: true}]),
      run("c", "current", "failed", []),
      run("c", "candidate", "completed", [])
    ]

    verdicts = Map.new(Probes.compare(runs), &{{&1.case_id, &1.probe_id}, &1.verdict})

    assert verdicts[{"a", "p"}] == "observed_regression"
    assert verdicts[{"b", "p"}] == "insufficient_evidence"
    assert verdicts[{"c", nil}] == "not_comparable"
  end

  defp run(case_id, arm, status, probes) do
    %{case_id: case_id, arm: arm, repetition: 1, task_status: status, probes: probes}
  end
end
