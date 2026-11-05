defmodule Handbean.Evaluation.Probes do
  @moduledoc """
  Scores mechanical and semantic evaluation probes without conflating judge
  availability with the model task outcome.
  """

  @max_quote_bytes 1_000

  @type judge_fun :: (map(), [map()] -> {:ok, [map()]} | {:error, term()})

  @spec score(map(), [map()], judge_fun() | nil, keyword()) :: [map()]
  def score(evidence, probes, judge_fun \\ nil, opts \\ [])
      when is_map(evidence) and is_list(probes) and is_list(opts) do
    {exact, semantic} = Enum.split_with(probes, &(&1.kind == "exact"))
    exact_results = Enum.map(exact, &score_exact(evidence, &1))
    semantic_results = score_semantic(evidence, semantic, judge_fun, opts)

    by_id = Map.new(exact_results ++ semantic_results, &{&1.id, &1})
    Enum.map(probes, &Map.fetch!(by_id, &1.id))
  end

  @spec compare([map()]) :: [map()]
  def compare(runs) when is_list(runs) do
    runs
    |> Enum.group_by(&{value(&1, :case_id), value(&1, :repetition)})
    |> Enum.flat_map(fn {{case_id, repetition}, paired} ->
      current = Enum.find(paired, &(value(&1, :arm) == "current"))
      candidate = Enum.find(paired, &(value(&1, :arm) == "candidate"))
      compare_pair(case_id, repetition, current, candidate)
    end)
    |> Enum.sort_by(&{&1.case_id, &1.repetition, &1.probe_id})
  end

  defp score_exact(evidence, probe) do
    haystack = target(evidence, probe.target)
    present? = is_binary(haystack) and String.contains?(haystack, probe.text)

    cond do
      present? ->
        probe_result(probe, probe.expect == "present", "present",
          evidence: exact_quote(haystack, probe.text),
          judge: %{status: "mechanical"}
        )

      incomplete?(haystack) ->
        probe_result(probe, nil, "unjudged",
          evidence: nil,
          judge: %{status: "unjudged", error: "incomplete_evidence"}
        )

      true ->
        probe_result(probe, probe.expect == "absent", "absent",
          evidence: nil,
          judge: %{status: "mechanical"}
        )
    end
  end

  defp score_semantic(_evidence, [], _judge_fun, _opts), do: []

  defp score_semantic(evidence, probes, judge_fun, opts) do
    limit = Keyword.get(opts, :semantic_evidence_limit, :infinity)

    {incomplete, complete} =
      Enum.split_with(probes, fn probe ->
        text = target(evidence, probe.target)
        incomplete?(text) or over_limit?(text, limit)
      end)

    incomplete_results =
      Enum.map(incomplete, fn probe ->
        probe_result(probe, nil, "unjudged",
          evidence: nil,
          judge: %{status: "unjudged", error: "incomplete_evidence"}
        )
      end)

    complete_results = score_complete_semantic(evidence, complete, judge_fun)
    by_id = Map.new(incomplete_results ++ complete_results, &{&1.id, &1})
    Enum.map(probes, &Map.fetch!(by_id, &1.id))
  end

  defp score_complete_semantic(_evidence, [], _judge_fun), do: []

  defp score_complete_semantic(_evidence, probes, nil) do
    Enum.map(probes, fn probe ->
      probe_result(probe, nil, "unjudged",
        evidence: nil,
        judge: %{status: "unjudged", error: "judge_not_configured"}
      )
    end)
  end

  defp score_complete_semantic(evidence, probes, judge_fun) when is_function(judge_fun, 2) do
    semantic_evidence = Map.new(Enum.map(probes, &{&1.target, target(evidence, &1.target)}))

    case safe_judge(judge_fun, semantic_evidence, probes) do
      {:ok, verdicts} -> score_verdicts(probes, verdicts)
      {:error, reason} -> judge_failed(probes, reason)
    end
  end

  defp safe_judge(judge_fun, evidence, probes) do
    try do
      case judge_fun.(evidence, probes) do
        {:ok, verdicts} -> normalize_verdicts(verdicts, probes)
        {:error, reason} -> {:error, reason}
        other -> {:error, {:invalid_judge_response, other}}
      end
    rescue
      error -> {:error, {:judge_exception, Exception.message(error)}}
    catch
      :exit, reason -> {:error, {:judge_exit, reason}}
      kind, reason -> {:error, {kind, reason}}
    end
  end

  defp normalize_verdicts(verdicts, probes) when is_list(verdicts) do
    expected_ids = MapSet.new(probes, & &1.id)

    result =
      Enum.reduce_while(verdicts, {:ok, %{}}, fn
        verdict, {:ok, acc} when is_map(verdict) ->
          id = value(verdict, :id)
          observed = value(verdict, :verdict)
          quote = value(verdict, :quote)

          cond do
            not is_binary(id) or not MapSet.member?(expected_ids, id) ->
              {:halt, {:error, :unexpected_verdict_id}}

            Map.has_key?(acc, id) ->
              {:halt, {:error, :duplicate_verdict_id}}

            observed not in ["present", "absent"] ->
              {:halt, {:error, :invalid_verdict}}

            not is_nil(quote) and not is_binary(quote) ->
              {:halt, {:error, :invalid_quote}}

            true ->
              {:cont, {:ok, Map.put(acc, id, %{verdict: observed, quote: quote})}}
          end

        _verdict, _acc ->
          {:halt, {:error, :invalid_verdict_object}}
      end)

    case result do
      {:ok, by_id} ->
        if map_size(by_id) == MapSet.size(expected_ids),
          do: {:ok, by_id},
          else: {:error, :missing_verdict}

      error ->
        error
    end
  end

  defp normalize_verdicts(_verdicts, _probes), do: {:error, :judge_not_array}

  defp score_verdicts(probes, verdicts) do
    Enum.map(probes, fn probe ->
      %{verdict: observed, quote: quote} = Map.fetch!(verdicts, probe.id)
      expected = if probe.kind == "fact", do: "present", else: "absent"

      probe_result(probe, observed == expected, observed,
        evidence: bounded_quote(quote),
        judge: %{status: "scored"}
      )
    end)
  end

  defp judge_failed(probes, reason) do
    error = Handbean.Log.Redactor.redact(inspect(reason, limit: 20, printable_limit: 1_000))

    Enum.map(probes, fn probe ->
      probe_result(probe, nil, "unjudged",
        evidence: nil,
        judge: %{status: "failed", error: error}
      )
    end)
  end

  defp probe_result(probe, passed?, observed, extra) do
    %{
      id: probe.id,
      kind: probe.kind,
      target: probe.target,
      text: probe.text,
      expect: probe.expect,
      observed: observed,
      passed: passed?,
      evidence: Keyword.fetch!(extra, :evidence),
      judge: Keyword.fetch!(extra, :judge)
    }
  end

  defp compare_pair(case_id, repetition, nil, _candidate) do
    [comparison(case_id, repetition, nil, "not_comparable", "missing_current_arm")]
  end

  defp compare_pair(case_id, repetition, _current, nil) do
    [comparison(case_id, repetition, nil, "not_comparable", "missing_candidate_arm")]
  end

  defp compare_pair(case_id, repetition, current, candidate) do
    cond do
      value(current, :task_status) != "completed" or value(candidate, :task_status) != "completed" ->
        [comparison(case_id, repetition, nil, "not_comparable", "arm_task_failed")]

      true ->
        current_probes = Map.new(value(current, :probes) || [], &{value(&1, :id), &1})
        candidate_probes = Map.new(value(candidate, :probes) || [], &{value(&1, :id), &1})

        (Map.keys(current_probes) ++ Map.keys(candidate_probes))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.map(fn probe_id ->
          compare_probe(
            case_id,
            repetition,
            probe_id,
            Map.get(current_probes, probe_id),
            Map.get(candidate_probes, probe_id)
          )
        end)
    end
  end

  defp compare_probe(case_id, repetition, probe_id, nil, _candidate) do
    comparison(case_id, repetition, probe_id, "not_comparable", "missing_current_probe")
  end

  defp compare_probe(case_id, repetition, probe_id, _current, nil) do
    comparison(case_id, repetition, probe_id, "not_comparable", "missing_candidate_probe")
  end

  defp compare_probe(case_id, repetition, probe_id, current, candidate) do
    case {value(current, :passed), value(candidate, :passed)} do
      {nil, _} ->
        comparison(case_id, repetition, probe_id, "insufficient_evidence", "current_unjudged")

      {_, nil} ->
        comparison(case_id, repetition, probe_id, "insufficient_evidence", "candidate_unjudged")

      {true, false} ->
        comparison(case_id, repetition, probe_id, "observed_regression", nil)

      {false, true} ->
        comparison(case_id, repetition, probe_id, "observed_improvement", nil)

      {current_passed, candidate_passed} when current_passed == candidate_passed ->
        comparison(case_id, repetition, probe_id, "no_observed_change", nil)
    end
  end

  defp comparison(case_id, repetition, probe_id, verdict, reason) do
    %{
      case_id: case_id,
      repetition: repetition,
      probe_id: probe_id,
      verdict: verdict,
      reason: reason
    }
  end

  defp target(evidence, "summary"),
    do: Map.get(evidence, "summary", Map.get(evidence, :summary, ""))

  defp target(evidence, "assistant"),
    do: Map.get(evidence, "assistant", Map.get(evidence, :assistant, ""))

  defp target(evidence, "trajectory"),
    do: Map.get(evidence, "trajectory", Map.get(evidence, :trajectory, ""))

  defp target(evidence, "workspace"),
    do: Map.get(evidence, "workspace", Map.get(evidence, :workspace, ""))

  defp exact_quote(haystack, needle) when is_binary(haystack) do
    case :binary.match(haystack, needle) do
      {start, length} ->
        from = max(start - 200, 0)
        available = min(byte_size(haystack) - from, length + 400)

        haystack
        |> binary_part(from, available)
        |> String.replace_invalid("")
        |> bounded_quote()

      :nomatch ->
        nil
    end
  end

  defp exact_quote(_haystack, _needle), do: nil

  defp over_limit?(text, limit) when is_binary(text) and is_integer(limit),
    do: byte_size(text) > limit

  defp over_limit?(_text, _limit), do: false

  defp incomplete?(text) when is_binary(text), do: String.contains?(text, "[evidence incomplete:")
  defp incomplete?(_text), do: false

  defp bounded_quote(value) when is_binary(value) do
    if byte_size(value) <= @max_quote_bytes do
      value
    else
      value
      |> binary_part(0, @max_quote_bytes)
      |> String.replace_invalid("")
      |> Kernel.<>("[truncated]")
    end
  end

  defp bounded_quote(_value), do: nil

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
