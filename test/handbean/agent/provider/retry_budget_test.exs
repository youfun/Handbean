defmodule Handbean.Agent.Provider.RetryBudgetTest do
  use ExUnit.Case, async: true

  alias Handbean.Agent.Provider.Retry

  test "hard account quota overrides retryable strings and status maps" do
    for phrase <- [
          "Usage Limit Reached",
          "INSUFFICIENT_QUOTA",
          "exceeded your current quota",
          "quota_exceeded",
          "quota exceeded",
          "Billing required",
          "out of credits",
          "insufficient credits",
          "credit balance",
          "insufficient_balance",
          "spending limit",
          "billing_hard_limit_reached"
        ],
        reason <- [
          "HTTP 429: #{phrase}",
          "RESOURCE_EXHAUSTED: #{phrase}",
          %{status: 429, reason: phrase},
          %{"status" => 429, "body" => %{"error" => %{"code" => phrase}}}
        ] do
      assert Retry.hard_quota_exhausted?(reason), inspect(reason)
      refute Retry.retryable?(reason), inspect(reason)
      assert Retry.should_retry_error?(reason, 0) == :exhausted
    end
  end

  test "transient RPM TPM and resource quotas still retry" do
    for reason <- [
          "HTTP 429: RPM quota reached",
          "HTTP 429: TPM quota reached",
          "RESOURCE_EXHAUSTED: per minute quota",
          "rate_limit_exceeded: retry later",
          %{status: 429, reason: "quota per minute"},
          %{"status" => 429, "reason" => "quota per minute"}
        ] do
      refute Retry.hard_quota_exhausted?(reason)
      assert Retry.retryable?(reason)
      assert {:retry, _} = Retry.should_retry_error?(reason, 0)
    end
  end

  defmodule HardQuotaReq do
    def post(_url, opts) do
      send(opts[:test_notify], {:quota_request, opts[:retry]})

      {:ok,
       %{
         status: 429,
         body: %{"error" => %{"message" => "account unavailable", "code" => "insufficient_quota"}}
       }}
    end
  end

  test "public Turn and direct compatible calls never retry hard quota" do
    provider_config = %{
      api_key: "test",
      base_url: "http://quota.test/v1",
      req_module: HardQuotaReq,
      req_options: [test_notify: self(), retry: :transient],
      max_retries: 3,
      retry_delay_base_ms: 1
    }

    assert {:error, _} =
             Handbean.Agent.Provider.OpenAICompat.complete([], [], provider_config)

    assert_receive {:quota_request, false}
    refute_receive {:quota_request, _}, 20

    config = %Handbean.Agent.Config{
      provider: Handbean.Agent.Provider.OpenAICompat,
      provider_config: provider_config,
      model: "fake",
      working_directory: File.cwd!(),
      context: %{}
    }

    result =
      config
      |> Handbean.Agent.State.init("hard quota")
      |> Handbean.Agent.Turn.run_loop(streaming: false)

    assert result.status == :error
    assert_receive {:quota_request, false}
    refute_receive {:quota_request, _}, 20
  end

  test "Retry-After seconds are not shortened by the cap and do not exceed remaining budget" do
    config = %{retry_delay_base_ms: 500, retry_delay_cap_ms: 30_000, jitter_ms: 0}

    assert Retry.delay_ms(0, config, retry_after_ms: 45_000, remaining_ms: 60_000) == 45_000

    assert Retry.delay_ms(0, config, retry_after_ms: 45_000, remaining_ms: 10_000) ==
             :budget_exceeded
  end

  test "OpenAI-compatible adapter keeps Retry-After seconds and Turn does not send a second request" do
    assert_retry_after_header_stops_second_request([{"retry-after", "45"}])
  end

  test "OpenAI-compatible adapter keeps an HTTP-date Retry-After and Turn does not send a second request" do
    later =
      DateTime.utc_now()
      |> DateTime.add(45, :second)
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

    assert_retry_after_header_stops_second_request([{"Retry-After", later}])
  end

  test "Turn does not issue the next provider call when Retry-After exceeds remaining budget" do
    parent = self()

    provider =
      Module.concat(__MODULE__, "RetryAfter#{System.unique_integer([:positive])}")

    defmodule provider do
      @behaviour Handbean.Agent.Provider

      def complete(_messages, _tool_defs, config) do
        send(config.notify, :provider_called)
        {:error, %{retry_after_ms: 45_000, reason: "HTTP 429: slow down"}}
      end

      def stream(messages, tool_defs, config, _on_chunk),
        do: complete(messages, tool_defs, config)
    end

    config = %Handbean.Agent.Config{
      provider: provider,
      provider_config: %{notify: parent, max_retries: 3},
      model: "fake",
      working_directory: File.cwd!(),
      context: %{}
    }

    state = Handbean.Agent.State.init(config, "retry")

    task =
      Task.async(fn ->
        Handbean.Agent.Turn.run_loop(state,
          run_deadline: System.monotonic_time(:millisecond) + 100
        )
      end)

    assert_receive :provider_called, 1_000
    refute_receive :provider_called, 150
    _ = Task.shutdown(task, :brutal_kill)
  end

  defp assert_retry_after_header_stops_second_request(headers) do
    parent = self()
    calls = :counters.new(1, [])

    defmodule RetryAfterReq do
      def post(_url, _opts) do
        {calls, parent, headers} = :persistent_term.get(:retry_after_stub)
        :counters.add(calls, 1, 1)
        send(parent, {:http, :counters.get(calls, 1)})
        {:ok, %{status: 429, body: %{"error" => %{"message" => "slow"}}, headers: headers}}
      end
    end

    :persistent_term.put(:retry_after_stub, {calls, parent, headers})

    config = %Handbean.Agent.Config{
      provider: Handbean.Agent.Provider.OpenAICompat,
      provider_config: %{
        api_key: "test",
        base_url: "http://retry-after.test/v1",
        req_module: RetryAfterReq,
        max_retries: 3,
        retry_delay_base_ms: 1
      },
      model: "fake",
      working_directory: File.cwd!(),
      context: %{}
    }

    state = Handbean.Agent.State.init(config, "retry header")

    task =
      Task.async(fn ->
        Handbean.Agent.Turn.run_loop(state,
          run_deadline: System.monotonic_time(:millisecond) + 80,
          streaming: false
        )
      end)

    assert_receive {:http, 1}, 1_000
    result = Task.await(task, 2_000)
    assert :counters.get(calls, 1) == 1
    assert result.status == :error
    assert result.error =~ "429" or result.error =~ "budget"
    refute_receive {:http, 2}, 50
  end

  test "cancel during backoff does not issue the next provider request" do
    parent = self()
    calls = :counters.new(1, [])

    provider =
      Module.concat(__MODULE__, "CancelBackoff#{System.unique_integer([:positive])}")

    defmodule provider do
      @behaviour Handbean.Agent.Provider

      def complete(_messages, _tool_defs, config) do
        :counters.add(config.calls, 1, 1)
        send(config.notify, {:provider_called, self()})
        {:error, "HTTP 429: slow down"}
      end

      def stream(messages, tool_defs, config, _on_chunk),
        do: complete(messages, tool_defs, config)
    end

    config = %Handbean.Agent.Config{
      provider: provider,
      provider_config: %{notify: parent, calls: calls, max_retries: 3, retry_delay_base_ms: 5_000},
      model: "fake",
      working_directory: File.cwd!(),
      context: %{}
    }

    state = Handbean.Agent.State.init(config, "cancel backoff")

    task =
      Task.async(fn ->
        Handbean.Agent.Turn.run_loop(state, streaming: false)
      end)

    assert_receive {:provider_called, turn_pid}, 2_000
    send(turn_pid, :run_cancelled)
    result = Task.await(task, 1_000)
    assert :counters.get(calls, 1) == 1
    assert result.status == :error
    refute_receive {:provider_called, _}, 80
  end

  test "an HTTP-date Retry-After is later than the 30s cap" do
    later =
      DateTime.utc_now()
      |> DateTime.add(40, :second)
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

    ms = Retry.parse_retry_after(later)
    assert ms > 30_000
    assert ms < 50_000
  end
end

defmodule Handbean.Agent.Provider.TitleRequestBudgetTest do
  use Handbean.DataCase, async: false

  import ExUnit.CaptureLog

  alias Handbean.ConversationTitleGenerator, as: Titles

  defmodule WaitingTitleProvider do
    def complete(_messages, [], config) do
      send(config.notify_pid, {:title_request, config})

      receive do
        :finish -> {:error, :timeout}
      end
    end
  end

  test "title config disables supported reasoning and isolates chat state but keeps identity" do
    config =
      Titles.title_provider_config(
        %{
          api: :openai_responses,
          model_meta: %{"reasoning" => true, "reasoningLevels" => ["none", "low", "high"]},
          conversation_id: "conversation",
          session_id: "old-session",
          reasoning: %{effort: "high"},
          include: ["reasoning.encrypted_content"],
          provider_state: %{response_id: "old"},
          previous_response_id: "old",
          built_in_tools: [%{type: "web_search"}],
          web_search: true,
          x_search: true,
          tool_choice: "required",
          parallel_tool_calls: true,
          use_previous_response_id: true,
          prompt_cache_key: "old",
          req_options: [
            retry: :transient,
            receive_timeout: 300_000,
            connect_options: [timeout: 5]
          ]
        },
        "current-conversation"
      )

    assert config.session_id == "current-conversation"
    assert config.reasoning == %{effort: "none"}
    assert config.max_tokens == 64
    assert config.max_retries == 0
    assert config.retry_count == 0
    assert config.transport_attempts == 1
    assert config.include == []
    refute config.use_previous_response_id
    refute config.prompt_cache_key
    refute config.stream
    assert config.req_options[:retry] == false
    assert config.req_options[:receive_timeout] == 20_000
    assert config.req_options[:connect_options] == [timeout: 5]

    for key <- [
          :conversation_id,
          :provider_state,
          :previous_response_id,
          :built_in_tools,
          :web_search,
          :x_search,
          :tool_choice,
          :parallel_tool_calls
        ] do
      refute Map.has_key?(config, key)
    end
  end

  test "reasoning-only models use minimal or low effort with a bounded output budget" do
    for {api, levels, expected} <- [
          {:openai_responses, ["low", "high"], %{reasoning: %{effort: "low"}}},
          {:openai, ["minimal", "low"], %{reasoning_effort: "minimal"}}
        ] do
      config =
        Titles.title_provider_config(%{
          api: api,
          conversation_id: "conversation",
          model_meta: %{"reasoning" => true, "reasoningLevels" => levels}
        })

      assert Map.take(config, Map.keys(expected)) == expected
      assert config.max_tokens == 256
      assert config.session_id == "conversation"
      assert config.include == []
    end
  end

  test "timeout stabilizes a provisional summary, logs once, and cannot trigger again" do
    {:ok, conversation} = Handbean.ConversationStore.create_free()
    id = conversation["id"]
    message = "Investigate a network timeout in Phoenix"
    assert {:ok, summary} = Titles.publish_provisional(id, message)
    assert {:ok, %{"title_source" => "fallback"}} = Handbean.ConversationStore.get_meta(id)

    config =
      Titles.title_provider_config(
        %{
          provider_module: WaitingTitleProvider,
          notify_pid: self(),
          title_timeout_ms: 20
        },
        id
      )

    previous_level = Logger.level()
    Logger.configure(level: :info)

    log =
      try do
        capture_log([level: :info], fn -> Titles.do_generate(id, message, config) end)
      after
        Logger.configure(level: previous_level)
      end

    assert_receive {:title_request, request_config}
    assert request_config.session_id == id
    refute_receive {:title_request, _}, 30
    assert length(Regex.scan(~r/\[TitleGenerator\]/, log)) == 1
    assert log =~ "Using message summary"

    assert {:ok, %{"title" => ^summary, "title_source" => "auto"}} =
             Handbean.ConversationStore.get_meta(id)

    assert Titles.maybe_generate(id, message, Map.put(config, :api_key, "test")) == :skip
    assert HandbeanWeb.WorkspaceLive.ConversationState.AutoTitle.titled?(summary, "auto")
  end

  test "failed generation does not overwrite a manual title" do
    {:ok, conversation} = Handbean.ConversationStore.create_free(title: "My chosen title")
    id = conversation["id"]
    config = %{provider_module: WaitingTitleProvider, notify_pid: self(), title_timeout_ms: 10}
    capture_log(fn -> Titles.do_generate(id, "different summary", config) end)

    assert {:ok, %{"title" => "My chosen title", "title_source" => "manual"}} =
             Handbean.ConversationStore.get_meta(id)
  end
end
