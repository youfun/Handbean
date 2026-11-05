defmodule HandbeanWeb.RemoteCIWebhookController do
  use HandbeanWeb, :controller

  alias Handbean.RemoteCI
  alias Handbean.RemoteCI.GitHub

  plug :no_store

  def github(conn, _params) do
    raw_body = conn.assigns[:remote_ci_raw_body] || ""

    case GitHub.verify_and_decode(raw_body, conn.req_headers) do
      {:ok, result} ->
        case RemoteCI.receive_github(result) do
          {:ok, _receipt} -> accepted(conn)
          {:error, _reason} -> conn |> put_status(503) |> json(%{error: "unavailable"})
        end

      {:error, :not_configured} ->
        conn |> put_status(503) |> json(%{error: "unavailable"})

      {:error, :unauthorized} ->
        conn |> put_status(401) |> json(%{error: "unauthorized"})

      {:error, :ignored} ->
        accepted(conn)

      {:error, _reason} ->
        conn |> put_status(503) |> json(%{error: "unavailable"})
    end
  end

  defp accepted(conn), do: conn |> put_status(202) |> json(%{accepted: true})
  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")
end
