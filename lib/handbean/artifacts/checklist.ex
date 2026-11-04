defmodule Handbean.Artifacts.Checklist do
  @moduledoc false

  alias EarmarkParser.Block

  # Earmark's block tree carries source lines and separates list items from code
  # and HTML. Its public HTML AST does not retain those positions.
  def tasks(content) when is_binary(content) and byte_size(content) <= 256 * 1024 do
    if String.valid?(content), do: parse_tasks(content), else: {:error, :invalid_content}
  end

  def tasks(_), do: {:error, :invalid_content}

  defp parse_tasks(content) do
    {blocks, _context} = EarmarkParser.Parser.parse_markdown(content, %EarmarkParser.Options{})
    lines = String.split(content, ~r/\r\n|\n|\r/)

    items =
      blocks
      |> collect(lines)
      |> Enum.sort_by(& &1.line)
      |> Enum.with_index()
      |> Enum.map(fn {item, index} -> Map.put(item, :index, index) end)

    {:ok, items}
  rescue
    _error in [ArgumentError, FunctionClauseError, MatchError, CaseClauseError] ->
      {:error, :unsupported_markdown}
  end

  def set_checked(content, index, checked) do
    with {:ok, items} <- tasks(content),
         %{line: line_number, marker_offset: marker_offset} <- Enum.at(items, index) do
      lines = Regex.split(~r/(?<=\n)|(?<=\r)(?!\n)/, content, trim: false)
      line = Enum.at(lines, line_number - 1)
      replacement = if checked, do: "x", else: " "

      <<prefix::binary-size(^marker_offset), _old, suffix::binary>> = line
      updated = prefix <> replacement <> suffix

      {:ok, lines |> List.replace_at(line_number - 1, updated) |> Enum.join()}
    else
      nil -> {:error, :task_not_found}
      error -> error
    end
  end

  defp collect(blocks, lines) when is_list(blocks) do
    Enum.flat_map(blocks, &collect(&1, lines))
  end

  defp collect(%Block.ListItem{lnb: line_number, blocks: blocks}, lines) do
    task = task_from_first_block(blocks, line_number, lines)
    task ++ collect(blocks, lines)
  end

  defp collect(%Block.List{blocks: blocks}, lines), do: collect(blocks, lines)
  defp collect(%Block.BlockQuote{blocks: blocks}, lines), do: collect(blocks, lines)
  defp collect(_, _lines), do: []

  defp task_from_first_block([%Block.Text{line: [first | _]} | _], line, lines),
    do: task(first, line, lines)

  defp task_from_first_block([%Block.Para{lines: [first | _]} | _], line, lines),
    do: task(first, line, lines)

  defp task_from_first_block(_, _, _), do: []

  defp task(first, line_number, lines) when is_binary(first) do
    source = Enum.at(lines, line_number - 1, "")

    case Regex.run(~r/^\[([ xX])\](?:[ \t]+(.*)|[ \t]*)$/, first) do
      [_, checked, text] -> item(source, line_number, checked, text)
      [_, checked] -> item(source, line_number, checked, "")
      _ -> []
    end
  end

  defp task(_, _, _), do: []

  defp item(source, line_number, checked, text) do
    case Regex.run(~r/\[[ xX]\](?=[ \t\r\n]|$)/, source, return: :index) do
      [{offset, 3}] ->
        [%{line: line_number, marker_offset: offset + 1, checked: checked != " ", text: text}]

      _ ->
        []
    end
  end
end
