defmodule Handbean.RemoteCI.GitHub do
  @moduledoc false

  @event "workflow_run"
  @action "completed"
  @signature_prefix "sha256="
  @delivery_pattern ~r/\A[[:alnum:]-]{1,128}\z/u
  @repository_pattern ~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/
  @sha_pattern ~r/\A[0-9a-fA-F]{40,64}\z/
  @conclusions ~w(action_required cancelled failure neutral skipped stale startup_failure success timed_out)

  def endpoint_path, do: "/api/webhooks/github/remote-ci"

  def configured? do
    match?({:ok, _secret}, secret())
  end

  def secret do
    config = Application.get_env(:handbean, :remote_ci_github, [])

    case config[:webhook_secret] do
      secret when is_binary(secret) and byte_size(secret) >= 16 -> {:ok, secret}
      _ -> {:error, :not_configured}
    end
  end

  def verify_and_decode(raw_body, headers) when is_binary(raw_body) and is_list(headers) do
    with {:ok, secret} <- secret(),
         {:ok, signature} <- one_header(headers, "x-hub-signature-256"),
         :ok <- verify_signature(raw_body, signature, secret),
         {:ok, event} <- one_header(headers, "x-github-event"),
         {:ok, delivery_id} <- one_header(headers, "x-github-delivery"),
         :ok <- validate_headers(event, delivery_id),
         {:ok, payload} <- Handbean.JSON.decode(raw_body),
         {:ok, result} <- normalize(payload, delivery_id) do
      {:ok, result}
    end
  end

  def verify_and_decode(_raw_body, _headers), do: {:error, :unauthorized}

  def normalize(payload, delivery_id) when is_map(payload) and is_binary(delivery_id) do
    workflow = payload["workflow_run"]
    repository = payload["repository"]

    result = %{
      delivery_id: delivery_id,
      repository_id: value(repository, "id"),
      repository: value(repository, "full_name"),
      workflow_id: value(workflow, "workflow_id"),
      run_id: value(workflow, "id"),
      run_attempt: value(workflow, "run_attempt"),
      head_sha: value(workflow, "head_sha"),
      conclusion: value(workflow, "conclusion"),
      url: nil
    }

    with true <- payload["action"] == @action,
         true <- value(workflow, "status") == @action,
         :ok <- validate_identity(result),
         true <- result.conclusion in @conclusions do
      {:ok, %{result | url: run_url(result)}}
    else
      _ -> {:error, :ignored}
    end
  end

  def normalize(_payload, _delivery_id), do: {:error, :ignored}

  def validate_registration(attrs) when is_map(attrs) do
    registration = %{
      repository_id: field(attrs, "repository_id"),
      repository: field(attrs, "repository"),
      workflow_id: field(attrs, "workflow_id"),
      run_id: field(attrs, "run_id"),
      run_attempt: field(attrs, "run_attempt") || 1,
      head_sha: field(attrs, "head_sha")
    }

    case validate_identity(registration) do
      :ok -> {:ok, registration}
      {:error, _reason} = error -> error
    end
  end

  def validate_registration(_attrs), do: {:error, :invalid_identity}

  defp verify_signature(raw_body, @signature_prefix <> supplied, secret) do
    expected = :crypto.mac(:hmac, :sha256, secret, raw_body) |> Base.encode16(case: :lower)
    supplied = String.downcase(supplied)

    if byte_size(supplied) == byte_size(expected) and
         Plug.Crypto.secure_compare(supplied, expected),
       do: :ok,
       else: {:error, :unauthorized}
  end

  defp verify_signature(_raw_body, _signature, _secret), do: {:error, :unauthorized}

  defp validate_headers(@event, delivery_id) do
    if Regex.match?(@delivery_pattern, delivery_id), do: :ok, else: {:error, :ignored}
  end

  defp validate_headers(_event, _delivery_id), do: {:error, :ignored}

  defp validate_identity(identity) do
    cond do
      not positive_integer?(identity.repository_id) -> {:error, :invalid_identity}
      not valid_repository?(identity.repository) -> {:error, :invalid_identity}
      not positive_integer?(identity.workflow_id) -> {:error, :invalid_identity}
      not positive_integer?(identity.run_id) -> {:error, :invalid_identity}
      not positive_integer?(identity.run_attempt) -> {:error, :invalid_identity}
      not valid_sha?(identity.head_sha) -> {:error, :invalid_identity}
      true -> :ok
    end
  end

  defp one_header(headers, name) do
    case for({key, value} <- headers, String.downcase(key) == name, do: value) do
      [value] when is_binary(value) and byte_size(value) <= 256 -> {:ok, value}
      _ -> {:error, :unauthorized}
    end
  end

  defp field(map, key), do: Handbean.Utils.SafeMap.get(map, key)

  defp value(map, key) when is_map(map), do: map[key]
  defp value(_map, _key), do: nil

  defp positive_integer?(value), do: is_integer(value) and value > 0

  defp valid_repository?(value) when is_binary(value) and byte_size(value) <= 200,
    do: Regex.match?(@repository_pattern, value)

  defp valid_repository?(_value), do: false

  defp valid_sha?(value) when is_binary(value), do: Regex.match?(@sha_pattern, value)
  defp valid_sha?(_value), do: false

  defp run_url(result),
    do: "https://github.com/#{result.repository}/actions/runs/#{result.run_id}"
end
