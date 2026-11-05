defmodule HandbeanWeb.RemoteCIBodyReader do
  @moduledoc false

  alias HandbeanWeb.RemoteCIWebhookBoundary

  @max_bytes RemoteCIWebhookBoundary.max_bytes()

  def read_body(conn, opts) do
    if RemoteCIWebhookBoundary.remote_ci_request?(conn) do
      read_remote_ci_body(conn, opts, [], 0)
    else
      Plug.Conn.read_body(conn, opts)
    end
  end

  defp read_remote_ci_body(conn, opts, chunks, size) do
    remaining = @max_bytes + 1 - size

    read_opts =
      opts
      |> Keyword.put(:length, remaining)
      |> Keyword.put(:read_length, min(remaining, 64_000))

    case Plug.Conn.read_body(conn, read_opts) do
      {:ok, chunk, conn} -> finish(conn, chunks, chunk, size)
      {:more, chunk, conn} -> continue(conn, opts, chunks, chunk, size)
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish(conn, chunks, chunk, size) do
    total = size + byte_size(chunk)
    if total > @max_bytes, do: raise(Plug.Parsers.RequestTooLargeError)

    body = chunks |> Enum.reverse([chunk]) |> IO.iodata_to_binary()
    {:ok, body, Plug.Conn.assign(conn, :remote_ci_raw_body, body)}
  end

  defp continue(conn, opts, chunks, chunk, size) do
    total = size + byte_size(chunk)
    if total > @max_bytes, do: raise(Plug.Parsers.RequestTooLargeError)
    read_remote_ci_body(conn, opts, [chunk | chunks], total)
  end
end
