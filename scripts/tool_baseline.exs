# Run with `mix run --no-start scripts/tool_baseline.exs` to avoid starting
# schedulers, providers, or other application services during measurement.
alias Handbean.Agent.{Config, State}
alias Handbean.Agent.Tool.Catalog
alias Handbean.Tool.Registry

Logger.configure(level: :warning)
{:ok, _} = Registry.start_link()

state =
  State.init(
    %Config{provider: Handbean.Agent.Provider.OpenAI, model: "baseline", context: %{}},
    "baseline"
  )

defs = Catalog.active_defs(state, [])
json_bytes = byte_size(Handbean.JSON.encode!(defs))

IO.puts(
  Handbean.JSON.encode!(%{
    tools: length(defs),
    json_bytes: json_bytes,
    byte_div_4_estimate: div(json_bytes + 3, 4),
    note: "Byte/4 is an estimate, not a model tokenizer measurement.",
    deferred: Enum.map(Registry.deferred_catalog(), & &1.name),
    tools_by_bytes:
      defs
      |> Enum.map(&%{name: &1.name, bytes: byte_size(Handbean.JSON.encode!(&1))})
      |> Enum.sort_by(&{-&1.bytes, &1.name})
  })
)
