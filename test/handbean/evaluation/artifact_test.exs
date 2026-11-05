defmodule Handbean.Evaluation.ArtifactTest do
  use ExUnit.Case, async: true

  alias Handbean.Evaluation.Artifact

  test "writes redacted JSON and a report that limits its claim" do
    output = Path.join(System.tmp_dir!(), "eval-artifact-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(output) end)

    artifact = %{
      schema_version: 1,
      claim: "Observed outcomes only; no statistical non-inferiority claim.",
      provider_config: %{api_key: "sk-this-is-a-secret-token-value"},
      runs: [
        %{
          case_id: "case",
          repetition: 1,
          arm: "current",
          task_status: "completed",
          probes: [%{id: "shared_failure", passed: false}]
        },
        %{
          case_id: "broken",
          repetition: 1,
          arm: "candidate",
          task_status: "failed",
          task_error: "timeout",
          probes: []
        }
      ],
      comparisons: [
        %{
          case_id: "case",
          repetition: 1,
          probe_id: "probe",
          verdict: "observed_regression",
          reason: nil
        }
      ]
    }

    assert {:ok, paths} = Artifact.write(output, artifact)
    assert {:ok, saved} = Artifact.load(paths.artifact)
    assert saved["provider_config"]["api_key"] == "[REDACTED]"

    report = File.read!(paths.report)

    assert report =~ "does not establish statistical non-inferiority" or
             report =~ "no statistical non-inferiority claim"

    assert report =~ "observed_regression"
    assert report =~ "broken run 1 candidate: failed (timeout)"
    assert report =~ "case run 1 current probe shared_failure: failed"
  end
end
