defmodule Handbean.Evaluation.Artifact do
  @moduledoc """
  Reads and writes redacted evaluation artifacts and a compact human report.
  """

  @max_artifact_bytes 50_000_000

  @spec write(Path.t(), map()) ::
          {:ok, %{artifact: Path.t(), report: Path.t()}} | {:error, term()}
  def write(output_dir, artifact) when is_binary(output_dir) and is_map(artifact) do
    artifact_path = Path.join(output_dir, "evaluation.json")
    report_path = Path.join(output_dir, "report.txt")
    redacted = Handbean.Log.Redactor.redact(artifact)

    with :ok <- File.mkdir_p(output_dir),
         :ok <- File.write(artifact_path, Handbean.JSON.encode!(redacted, pretty: true)),
         :ok <- File.write(report_path, report(redacted)) do
      {:ok, %{artifact: artifact_path, report: report_path}}
    end
  end

  @spec load(Path.t()) :: {:ok, map()} | {:error, term()}
  def load(path) when is_binary(path) do
    with {:ok, stat} <- File.stat(path),
         true <- stat.size <= @max_artifact_bytes,
         {:ok, body} <- File.read(path),
         {:ok, %{"schema_version" => 1} = artifact} <- Handbean.JSON.decode(body) do
      {:ok, artifact}
    else
      false -> {:error, :artifact_too_large}
      {:ok, _other} -> {:error, :invalid_artifact}
      error -> error
    end
  end

  defp report(artifact) do
    runs = value(artifact, :runs) || []
    comparisons = value(artifact, :comparisons) || []

    task_counts = Enum.frequencies_by(runs, &(value(&1, :task_status) || "unknown"))
    verdict_counts = Enum.frequencies_by(comparisons, &(value(&1, :verdict) || "unknown"))

    [
      "Handbean current/candidate evaluation",
      "",
      value(artifact, :claim),
      "",
      "Runs: #{length(runs)}",
      "Task outcomes: #{format_counts(task_counts)}",
      "Probe comparisons: #{format_counts(verdict_counts)}",
      "",
      "Task failures:",
      task_failure_lines(runs),
      "",
      "Failed or unjudged arm probes:",
      arm_probe_failure_lines(runs),
      "",
      "Regressions:",
      regression_lines(comparisons),
      "",
      "Not comparable or insufficient evidence:",
      uncertain_lines(comparisons),
      ""
    ]
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp task_failure_lines(runs) do
    runs
    |> Enum.reject(&(value(&1, :task_status) == "completed"))
    |> Enum.map(fn run ->
      "- #{value(run, :case_id)} run #{value(run, :repetition)} #{value(run, :arm)}: " <>
        "#{value(run, :task_status)} (#{value(run, :task_error) || "unknown error"})"
    end)
    |> strings_or_none()
  end

  defp arm_probe_failure_lines(runs) do
    runs
    |> Enum.flat_map(fn run ->
      (value(run, :probes) || [])
      |> Enum.reject(&(value(&1, :passed) == true))
      |> Enum.map(fn probe ->
        result = if is_nil(value(probe, :passed)), do: "unjudged", else: "failed"

        "- #{value(run, :case_id)} run #{value(run, :repetition)} #{value(run, :arm)} " <>
          "probe #{value(probe, :id)}: #{result}"
      end)
    end)
    |> strings_or_none()
  end

  defp strings_or_none([]), do: ["(none)"]
  defp strings_or_none(items), do: items

  defp regression_lines(comparisons) do
    comparisons
    |> Enum.filter(&(value(&1, :verdict) == "observed_regression"))
    |> lines_or_none()
  end

  defp uncertain_lines(comparisons) do
    comparisons
    |> Enum.filter(&(value(&1, :verdict) in ["not_comparable", "insufficient_evidence"]))
    |> lines_or_none()
  end

  defp lines_or_none([]), do: ["(none)"]

  defp lines_or_none(items) do
    Enum.map(items, fn item ->
      "- #{value(item, :case_id)} run #{value(item, :repetition)} " <>
        "probe #{value(item, :probe_id) || "(run)"}: #{value(item, :verdict)}" <>
        reason_suffix(value(item, :reason))
    end)
  end

  defp reason_suffix(nil), do: ""
  defp reason_suffix(reason), do: " (#{reason})"

  defp format_counts(counts) when map_size(counts) == 0, do: "(none)"

  defp format_counts(counts) do
    counts
    |> Enum.sort()
    |> Enum.map_join(", ", fn {label, count} -> "#{label}=#{count}" end)
  end

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
