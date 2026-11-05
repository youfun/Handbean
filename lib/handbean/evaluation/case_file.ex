defmodule Handbean.Evaluation.CaseFile do
  @moduledoc """
  Loads the bounded, declarative corpus used by the current/candidate evaluator.

  Case files are data, never executable instructions. The loader rejects unknown
  fields so a misspelled budget or probe target cannot silently change what an
  evaluation measures.
  """

  @max_bytes 1_000_000
  @max_cases 100
  @max_rounds 20
  @max_messages 200
  @max_string_bytes 100_000
  @probe_kinds ~w(exact fact absent)
  @probe_targets ~w(summary assistant trajectory workspace)
  @case_fields ~w(id description kind rounds prompt steer tools probes evidence_files)
  @probe_fields ~w(id kind target text expect)
  @message_fields ~w(role content)

  @spec load(Path.t()) :: {:ok, [map()]} | {:error, term()}
  def load(path) when is_binary(path) do
    with {:ok, stat} <- File.stat(path),
         :ok <- validate_size(stat.size),
         {:ok, body} <- File.read(path),
         {:ok, decoded} <- Handbean.JSON.decode(body),
         {:ok, cases} <- root_cases(decoded),
         :ok <- validate_case_count(cases) do
      validate_cases(cases)
    end
  end

  def load(_path), do: {:error, :invalid_path}

  defp validate_size(size) when size <= @max_bytes, do: :ok
  defp validate_size(_size), do: {:error, :case_file_too_large}

  defp root_cases(%{"schema_version" => 1, "cases" => cases}) when is_list(cases),
    do: {:ok, cases}

  defp root_cases(_decoded), do: {:error, :invalid_case_file}

  defp validate_case_count(cases) when cases != [] and length(cases) <= @max_cases, do: :ok
  defp validate_case_count(_cases), do: {:error, :invalid_case_count}

  defp validate_cases(cases) do
    cases
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {case_data, index}, {:ok, acc} ->
      case validate_case(case_data) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_case, index, reason}}}
      end
    end)
    |> case do
      {:ok, validated} -> unique_case_ids(Enum.reverse(validated))
      error -> error
    end
  end

  defp validate_case(case_data) when is_map(case_data) do
    with :ok <- known_fields(case_data, @case_fields),
         {:ok, id} <- identifier(case_data["id"]),
         {:ok, description} <- bounded_string(case_data["description"], false),
         {:ok, kind} <- case_kind(case_data["kind"]),
         {:ok, input} <- validate_input(kind, case_data),
         {:ok, probes} <- validate_probes(case_data["probes"]),
         {:ok, evidence_files} <- evidence_files(case_data["evidence_files"] || []) do
      {:ok,
       input
       |> Map.merge(%{
         id: id,
         description: description,
         kind: kind,
         probes: probes,
         evidence_files: evidence_files
       })}
    end
  end

  defp validate_case(_case_data), do: {:error, :not_an_object}

  defp validate_input(:summary, case_data) do
    with {:ok, rounds} <- summary_rounds(case_data["rounds"]),
         :ok <- forbidden(case_data, ~w(prompt steer tools)) do
      {:ok, %{rounds: rounds}}
    end
  end

  defp validate_input(:agent, case_data) do
    with {:ok, prompt} <- bounded_string(case_data["prompt"], false),
         {:ok, steer} <- optional_string(case_data["steer"]),
         {:ok, tools} <- tools(case_data["tools"] || []),
         :ok <- forbidden(case_data, ~w(rounds)) do
      {:ok, %{prompt: prompt, steer: steer, tools: tools}}
    end
  end

  defp summary_rounds(rounds)
       when is_list(rounds) and rounds != [] and length(rounds) <= @max_rounds do
    rounds
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {round, index}, {:ok, acc} ->
      case messages(round) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_round, index, reason}}}
      end
    end)
    |> then(fn
      {:ok, validated} -> {:ok, Enum.reverse(validated)}
      error -> error
    end)
  end

  defp summary_rounds(_rounds), do: {:error, :invalid_rounds}

  defp messages(messages)
       when is_list(messages) and messages != [] and length(messages) <= @max_messages do
    messages
    |> Enum.reduce_while({:ok, []}, fn message, {:ok, acc} ->
      case validate_message(message) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, validated} -> {:ok, Enum.reverse(validated)}
      error -> error
    end)
  end

  defp messages(_messages), do: {:error, :invalid_messages}

  defp validate_message(message) when is_map(message) do
    with :ok <- known_fields(message, @message_fields),
         true <- message["role"] in ~w(user assistant),
         {:ok, content} <- bounded_string(message["content"], false) do
      {:ok, %{role: message_role(message["role"]), content: content}}
    else
      false -> {:error, :invalid_message_role}
      error -> error
    end
  end

  defp validate_message(_message), do: {:error, :invalid_message}

  defp message_role("user"), do: :user
  defp message_role("assistant"), do: :assistant

  defp validate_probes(probes) when is_list(probes) and probes != [] do
    probes
    |> Enum.reduce_while({:ok, []}, fn probe, {:ok, acc} ->
      case validate_probe(probe) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, validated} -> validated |> Enum.reverse() |> unique_probe_ids()
      error -> error
    end
  end

  defp validate_probes(_probes), do: {:error, :invalid_probes}

  defp validate_probe(probe) when is_map(probe) do
    with :ok <- known_fields(probe, @probe_fields),
         {:ok, id} <- identifier(probe["id"]),
         true <- probe["kind"] in @probe_kinds,
         true <- probe["target"] in @probe_targets,
         {:ok, text} <- bounded_string(probe["text"], false),
         {:ok, expect} <- probe_expectation(probe["kind"], probe["expect"]) do
      {:ok,
       %{
         id: id,
         kind: probe["kind"],
         target: probe["target"],
         text: text,
         expect: expect
       }}
    else
      false -> {:error, :invalid_probe}
      error -> error
    end
  end

  defp validate_probe(_probe), do: {:error, :invalid_probe}

  defp probe_expectation("exact", value) when value in ["present", "absent"], do: {:ok, value}
  defp probe_expectation("exact", nil), do: {:ok, "present"}
  defp probe_expectation(kind, nil) when kind in ["fact", "absent"], do: {:ok, kind}
  defp probe_expectation(_kind, _value), do: {:error, :invalid_probe_expectation}

  defp tools(tools) when is_list(tools) and length(tools) <= 20 do
    if Enum.all?(tools, &(&1 in ~w(read bash))) do
      {:ok, Enum.uniq(tools)}
    else
      {:error, :invalid_tools}
    end
  end

  defp tools(_tools), do: {:error, :invalid_tools}

  defp evidence_files(files) when is_list(files) and length(files) <= 20 do
    if Enum.all?(files, &safe_relative_path?/1),
      do: {:ok, Enum.uniq(files)},
      else: {:error, :invalid_evidence_files}
  end

  defp evidence_files(_files), do: {:error, :invalid_evidence_files}

  defp safe_relative_path?(path) when is_binary(path) and byte_size(path) <= 500 do
    path != "" and Path.type(path) == :relative and
      not Enum.any?(Path.split(path), &(&1 in ["..", "."]))
  end

  defp safe_relative_path?(_path), do: false

  defp case_kind("summary"), do: {:ok, :summary}
  defp case_kind("agent"), do: {:ok, :agent}
  defp case_kind(_kind), do: {:error, :invalid_kind}

  defp identifier(value) when is_binary(value) do
    if Regex.match?(~r/\A[a-z][a-z0-9_-]{0,63}\z/, value),
      do: {:ok, value},
      else: {:error, :invalid_id}
  end

  defp identifier(_value), do: {:error, :invalid_id}

  defp bounded_string(value, empty?) when is_binary(value) do
    if byte_size(value) <= @max_string_bytes and (empty? or String.trim(value) != ""),
      do: {:ok, value},
      else: {:error, :invalid_string}
  end

  defp bounded_string(_value, _empty?), do: {:error, :invalid_string}

  defp optional_string(nil), do: {:ok, nil}
  defp optional_string(value), do: bounded_string(value, false)

  defp known_fields(map, allowed) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      fields -> {:error, {:unknown_fields, Enum.sort(fields)}}
    end
  end

  defp forbidden(map, fields) do
    case Enum.filter(fields, &Map.has_key?(map, &1)) do
      [] -> :ok
      present -> {:error, {:forbidden_fields, present}}
    end
  end

  defp unique_case_ids(cases) do
    if unique_ids?(cases), do: {:ok, cases}, else: {:error, :duplicate_case_id}
  end

  defp unique_probe_ids(probes) do
    if unique_ids?(probes), do: {:ok, probes}, else: {:error, :duplicate_probe_id}
  end

  defp unique_ids?(items) do
    ids = Enum.map(items, & &1.id)
    length(ids) == MapSet.size(MapSet.new(ids))
  end
end
