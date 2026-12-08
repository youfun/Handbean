defmodule Handbean.Tool.Memory.MemRecall do
  @moduledoc """
  Memory recall tool — searches engrams by query.

  Part of the memory toolset: recall / learn / reinforce / associate.
  """

  @behaviour Handbean.Agent.Tool

  alias Handbean.Tool.Memory.Scope

  @impl true
  def name, do: "mem_recall"

  @impl true
  def description do
    "Search memory before assuming user/project facts; use distinctive keywords, not sentences."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        query: %{
          type: "string",
          description: "Distinctive keywords"
        },
        limit: %{type: "integer", description: "Max results", default: 10}
      },
      required: ["query"]
    }
  end

  @impl true
  def max_result_chars, do: 5_000

  @impl true
  def concurrent?, do: false

  @impl true
  def execute(%{"query" => query} = input, context) do
    opts = [limit: Map.get(input, "limit", 10)] ++ Scope.options(context)
    results = Handbean.Memory.MemoryStore.recall(query, opts)

    if results == [] do
      {:ok, "No memories found."}
    else
      formatted =
        results
        |> Enum.with_index(1)
        |> Enum.map_join("\n", fn {engram, idx} ->
          """
          #{idx}. <stored-knowledge id="#{engram.id}" kind="#{engram.kind}" scope="#{scope(engram)}">
          #{engram.content}
          </stored-knowledge>
          """
        end)

      {:ok, formatted, %{count: length(results), results: results}}
    end
  end

  def execute(_input, _context), do: {:error, "query is required"}

  defp scope(%{short_term: true}), do: "short-term"

  defp scope(%{metadata: %{} = metadata}) do
    Handbean.Utils.SafeMap.get_any(metadata, "scope", :scope) || "long-term"
  end

  defp scope(_engram), do: "long-term"
end
