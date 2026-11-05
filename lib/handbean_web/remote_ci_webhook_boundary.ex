defmodule HandbeanWeb.RemoteCIWebhookBoundary do
  @moduledoc false

  import Plug.Conn

  alias Handbean.RemoteCI.GitHub

  @path_info GitHub.endpoint_path() |> String.split("/", trim: true)
  @max_bytes 1_048_576

  def init(opts), do: opts

  def call(conn, _opts) do
    if remote_ci_request?(conn), do: validate_json_request(conn), else: conn
  end

  def max_bytes, do: @max_bytes

  def remote_ci_request?(%{method: "POST", path_info: path_info}), do: path_info == @path_info
  def remote_ci_request?(_conn), do: false

  defp validate_json_request(conn) do
    with [content_type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _params} <- Plug.Conn.Utils.media_type(content_type) do
      conn
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(415, ~s({"error":"unsupported_media_type"}))
        |> halt()
    end
  end
end
