defmodule HandbeanWeb.AvailableModelsLiveTest do
  use HandbeanWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Handbean.Agent.ModelConfig

  setup do
    Application.put_env(:handbean, :catalog_req_module, __MODULE__.CatalogReq)

    on_exit(fn -> Application.delete_env(:handbean, :catalog_req_module) end)

    home_dir = isolate_sigil_home!()
    write_test_models_config(Path.join(home_dir, ".handbean/models.json"))
    :ok
  end

  test "default provider rejects malformed events and remains usable", %{conn: conn} do
    :ok = ModelConfig.add_provider("test_provider", %{"name" => "Test", "models" => []})

    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    path = ModelConfig.config_file_path()
    original = File.read!(path)

    for params <- [%{}, %{"id" => nil}, %{"id" => %{}}, %{"id" => "missing-provider"}] do
      render_click(view, "toggle_default_provider", params)
      assert File.read!(path) == original
      assert has_element?(view, "button[phx-click='clear_error']")
    end

    view
    |> element("button[phx-click='select_provider'][phx-value-id='test_provider']")
    |> render_click()

    view |> element("input[phx-click='toggle_default_provider']") |> render_click()

    assert Handbean.JSON.decode!(File.read!(path))["defaultProvider"] == "test_provider"
    refute has_element?(view, "button[phx-click='clear_error']")
  end

  test "sets a legacy provider with a nameless model as default", %{conn: conn} do
    path = ModelConfig.config_file_path()
    assert :ok = ModelConfig.ensure_config()
    config = path |> File.read!() |> Handbean.JSON.decode!()

    legacy_provider = %{
      "name" => "mg",
      "api" => "openai-responses",
      "baseUrl" => "https://example.test/v1",
      "models" => [
        %{
          "id" => "cursor/gemini-4-argon",
          "reasoning" => true,
          "reasoningLevels" => ["low", "high"]
        }
      ]
    }

    config = put_in(config, ["providers", "mg"], legacy_provider)
    File.write!(path, Handbean.JSON.encode!(config))

    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element("button[phx-click='select_provider'][phx-value-id='mg']")
    |> render_click()

    view |> element("input[phx-click='toggle_default_provider']") |> render_click()

    persisted = path |> File.read!() |> Handbean.JSON.decode!()
    assert persisted["defaultProvider"] == "mg"
    assert persisted["defaultModel"] == "cursor/gemini-4-argon"

    assert get_in(persisted, ["providers", "mg", "models", Access.at(0), "name"]) ==
             "cursor/gemini-4-argon"

    {:ok, reloaded_view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    reloaded_view
    |> element("button[phx-click='select_provider'][phx-value-id='mg']")
    |> render_click()

    assert has_element?(
             reloaded_view,
             "label.settings-toggle input[type='checkbox'][disabled]"
           )

    refute has_element?(reloaded_view, "button[phx-click='clear_error']")
  end

  test "llm_db autofills provider defaults from the provider id", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="open_add_provider"]|)
    |> render_click()

    view
    |> form(~s|form[phx-submit="submit_add_provider"]|, %{
      "add_provider" => %{"id" => "openai", "api_key" => "sk-test"}
    })
    |> render_submit()

    html = render_async(view, 5_000)

    assert html =~ "OpenAI"
    assert html =~ "https://api.openai.com/v1"
    refute html =~ "env:OPENAI_API_KEY"
    refute html =~ "env:VAR"
    refute html =~ "环境变量"
    refute html =~ "Supports env:VAR"
    refute html =~ "初始模型"
    refute html =~ "命中 llm_db"
  end

  test "adding a provider fetches its model list", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="open_add_provider"]|)
    |> render_click()

    render_submit(view, "submit_add_provider", %{
      "add_provider" => %{
        "name" => "Moonshot",
        "id" => "",
        "api" => "openai-chat-completions",
        "base_url" => "https://api.moonshot.cn/v1",
        "api_key" => "sk-test"
      }
    })

    html = render_async(view, 5_000)
    assert html =~ "Fetched"

    {:ok, config} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()
    provider = get_in(config, ["providers", "moonshotai_cn"])

    assert provider["name"] == "Moonshot AI (China)"
    assert Enum.any?(provider["models"], &(&1["id"] == "remote-model"))
    assert provider["baseUrl"] == "https://api.moonshot.cn/v1"
    assert provider["api"] == "openai-chat-completions"
  end

  test "llm_db autofills model defaults from the model id", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="open_add_model"]|)
    |> render_click()

    view
    |> form(~s|form[phx-submit="submit_add_model"]|, %{
      "add_model" => %{"id" => "gpt-4o-mini"}
    })
    |> render_submit()

    {:ok, config} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()

    model =
      config
      |> get_in(["providers", "stepfun", "models"])
      |> Enum.find(&(&1["id"] == "gpt-4o-mini"))

    assert model["name"] == "GPT-4o mini"
    assert model["maxTokens"] == 16_384
    assert model["cost"]["input"] == 0.15
    assert model["cost"]["output"] == 0.6
  end

  test "submitting a model stores the price entered on the model form", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="open_add_model"]|)
    |> render_click()

    render_submit(view, "submit_add_model", %{
      "add_model" => %{
        "id" => "custom-priced",
        "name" => "Custom Priced",
        "type" => "text",
        "context_window" => "200000",
        "max_tokens" => "64000",
        "price_input" => "3",
        "price_output" => "15",
        "price_cache_read" => "0.3",
        "price_cache_write" => "3.75",
        "price_reasoning" => ""
      }
    })

    {:ok, config} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()

    model =
      config
      |> get_in(["providers", "stepfun", "models"])
      |> Enum.find(&(&1["id"] == "custom-priced"))

    assert model["cost"] == %{
             "input" => 3.0,
             "output" => 15.0,
             "cache_read" => 0.3,
             "cache_write" => 3.75
           }

    refute Map.has_key?(model, "reasoning")
  end

  test "adding a model marked as reasoning stores the flag and default level", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="open_add_model"]|)
    |> render_click()

    render_submit(view, "submit_add_model", %{
      "add_model" => %{
        "id" => "custom-reasoner",
        "name" => "Custom Reasoner",
        "type" => "text",
        "context_window" => "256000",
        "max_tokens" => "8192",
        "reasoning" => "true"
      }
    })

    {:ok, config} =
      ModelConfig.config_file_path()
      |> File.read!()
      |> Handbean.JSON.decode()

    model =
      config
      |> get_in(["providers", "stepfun", "models"])
      |> Enum.find(&(&1["id"] == "custom-reasoner"))

    assert model["reasoning"] == true
    assert model["defaultReasoning"] == "medium"
    assert model["thinkingLevelMap"]["high"] == "high"

    html = render(view)
    assert html =~ "custom-reasoner"

    for level <- [
          "None (use provider default)",
          "Minimal",
          "Low",
          "Medium",
          "High",
          "X-High",
          "max",
          "ultra"
        ] do
      assert html =~ level
    end
  end

  test "adding a grok model stores only the selected reasoning levels", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="open_add_model"]|)
    |> render_click()

    render_submit(view, "submit_add_model", %{
      "add_model" => %{
        "id" => "grok-4.7",
        "name" => "Grok 4.7",
        "type" => "text",
        "reasoning" => "true",
        "reasoning_levels" => ["", "low", "xhigh"]
      }
    })

    {:ok, config} =
      ModelConfig.config_file_path()
      |> File.read!()
      |> Handbean.JSON.decode()

    model =
      config
      |> get_in(["providers", "stepfun", "models"])
      |> Enum.find(&(&1["id"] == "grok-4.7"))

    assert model["reasoning"] == true
    assert model["defaultReasoning"] == "low"
    assert model["thinkingLevelMap"]["low"] == "low"
    assert model["thinkingLevelMap"]["medium"] == nil
    assert model["thinkingLevelMap"]["xhigh"] == "high"
    refute Map.has_key?(model["thinkingLevelMap"], "off")

    html = render(view)
    assert Regex.match?(~r/grok-4\.7.*?None \(use provider default\).*?Low\s*\/\s*X-High/s, html)
    refute Regex.match?(~r/grok-4\.7.*?Off\s*\/\s*Minimal/s, html)
  end

  defmodule MockXaiReq do
    def post(url, opts) do
      replies = :ets.lookup_element(:xai_oauth_live_mock, :replies, 2)
      calls = :ets.lookup_element(:xai_oauth_live_mock, :calls, 2)
      :ets.insert(:xai_oauth_live_mock, {:calls, calls ++ [{url, opts}]})

      case replies do
        [reply | rest] ->
          :ets.insert(:xai_oauth_live_mock, {:replies, rest})
          reply

        [] ->
          flunk("Unexpected xAI OAuth request to #{url}")
      end
    end
  end

  test "xAI subscription login starts the device flow and shows the user code", %{conn: conn} do
    :ets.new(:xai_oauth_live_mock, [:named_table, :public, :set])
    :ets.insert(:xai_oauth_live_mock, {:calls, []})
    Application.put_env(:handbean, :xai_oauth_req_module, MockXaiReq)

    on_exit(fn ->
      Application.delete_env(:handbean, :xai_oauth_req_module)

      if :ets.whereis(:xai_oauth_live_mock) != :undefined do
        :ets.delete(:xai_oauth_live_mock)
      end
    end)

    :ets.insert(
      :xai_oauth_live_mock,
      {:replies,
       [
         {:ok,
          %{
            status: 200,
            body: %{
              "device_code" => "device-code",
              "user_code" => "ABCD-1234",
              "verification_uri" => "https://accounts.x.ai/oauth2/device",
              "verification_uri_complete" =>
                "https://accounts.x.ai/oauth2/device?user_code=ABCD-1234",
              "expires_in" => 900,
              "interval" => 5
            }
          }}
       ]}
    )

    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    html =
      view
      |> element(~s|button[phx-click="open_subscription_login"]|)
      |> render_click()

    assert html =~ "Select provider to configure"
    assert html =~ "xAI (Grok/X subscription)"

    view
    |> element(~s|button[phx-click="start_subscription_oauth"][phx-value-id="xai"]|)
    |> render_click()

    overlay = view |> element(".settings-overlay") |> render()

    assert overlay =~ "ABCD-1234"
    assert overlay =~ "https://accounts.x.ai/oauth2/device?user_code=ABCD-1234"
    assert overlay =~ "xAI (Grok/X subscription)"
    assert overlay =~ "Waiting for authentication..."

    {:ok, config} =
      ModelConfig.config_file_path()
      |> File.read!()
      |> Handbean.JSON.decode()

    provider = get_in(config, ["providers", "xai"])
    assert provider["authType"] == "oauth"
    assert provider["api"] == "openai-responses"
    assert provider["models"] == []
    assert render(view) =~ "refresh_provider_models"
  end

  test "reopening xAI login keeps the saved grok model instead of inserting a catalog", %{
    conn: conn
  } do
    :ets.new(:xai_oauth_live_mock, [:named_table, :public, :set])
    :ets.insert(:xai_oauth_live_mock, {:calls, []})
    Application.put_env(:handbean, :xai_oauth_req_module, MockXaiReq)

    on_exit(fn ->
      Application.delete_env(:handbean, :xai_oauth_req_module)

      if :ets.whereis(:xai_oauth_live_mock) != :undefined do
        :ets.delete(:xai_oauth_live_mock)
      end
    end)

    :ets.insert(
      :xai_oauth_live_mock,
      {:replies,
       [
         {:ok,
          %{
            status: 200,
            body: %{
              "device_code" => "device-1",
              "user_code" => "ABCD-1234",
              "verification_uri" => "https://accounts.x.ai/oauth2/device",
              "expires_in" => 900,
              "interval" => 5
            }
          }}
       ]}
    )

    :ok =
      ModelConfig.add_provider("xai", %{
        "name" => "xAI",
        "provider" => "openai",
        "baseUrl" => "https://api.x.ai/v1",
        "api" => "openai-responses",
        "authType" => "oauth",
        "models" => [
          %{
            "id" => "grok-4.7",
            "name" => "Custom Grok 4.7",
            "reasoning" => true,
            "input" => ["text"],
            "contextWindow" => 500_000,
            "maxTokens" => 32_000
          }
        ]
      })

    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="open_subscription_login"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="start_subscription_oauth"][phx-value-id="xai"]|)
    |> render_click()

    {:ok, config} =
      ModelConfig.config_file_path()
      |> File.read!()
      |> Handbean.JSON.decode()

    models = get_in(config, ["providers", "xai", "models"])
    grok_47 = Enum.find(models, &(&1["id"] == "grok-4.7"))

    assert grok_47["name"] == "Custom Grok 4.7"
    assert grok_47["input"] == ["text"]
    refute Enum.any?(models, &(&1["id"] == "grok-4.6"))
    refute Enum.any?(models, &(&1["id"] == "grok-4.3"))
  end

  test "Cursor subscription login shows the browser authorization URL", %{conn: conn} do
    {:ok, view, html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    assert html =~ "Subscription Sign-in" or html =~ "订阅登录"

    html =
      view
      |> element(~s|button[phx-click="open_subscription_login"]|)
      |> render_click()

    assert html =~ "Cursor (account subscription)"

    view
    |> element(~s|button[phx-click="start_subscription_oauth"][phx-value-id="cursor"]|)
    |> render_click()

    overlay = view |> element(".settings-overlay") |> render()
    assert overlay =~ "https://cursor.com/loginDeepControl"
    assert overlay =~ "Waiting for authentication..."
    assert overlay =~ "unofficial protocol"
    refute overlay =~ "user_code"

    {:ok, config} =
      ModelConfig.config_file_path()
      |> File.read!()
      |> Handbean.JSON.decode()

    provider = get_in(config, ["providers", "cursor"])
    assert provider["authType"] == "oauth"
    assert provider["api"] == "cursor-agent"
    assert provider["models"] == []
  end

  test "default provider browser payload without value keeps providers added after mount", %{
    conn: conn
  } do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    stale_socket = :sys.get_state(view.pid).socket

    assert :ok =
             ModelConfig.add_provider("added-later", %{
               "name" => "Added Later",
               "api" => "openai-chat-completions",
               "models" => []
             })

    assert {:noreply, _socket} =
             HandbeanWeb.AvailableModelsLive.handle_event(
               "toggle_default_provider",
               %{"id" => "stepfun"},
               stale_socket
             )

    assert {:ok, saved} = ModelConfig.read_config()
    assert Map.has_key?(saved["providers"], "added-later")
  end

  # LiveView drops cancelled task replies before handle_async/3. Exercise the
  # additional attempt guard directly for a reply racing a newer discovery.
  test "stale Cursor discovery callback cannot overwrite a newer attempt", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    socket =
      :sys.get_state(view.pid).socket |> Phoenix.Component.assign(:cursor_discover_attempt, 1000)

    original = File.read!(ModelConfig.config_file_path())

    assert {:noreply, unchanged} =
             HandbeanWeb.AvailableModelsLive.handle_async(
               {:cursor_models, 999},
               {:ok, {:ok, [%{"id" => "late", "name" => "Late"}]}},
               socket
             )

    assert unchanged.assigns.cursor_discover_attempt == 1000
    assert unchanged.assigns.providers == socket.assigns.providers
    assert File.read!(ModelConfig.config_file_path()) == original
  end

  test "cancelling Cursor login hides the overlay", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="open_subscription_login"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="start_subscription_oauth"][phx-value-id="cursor"]|)
    |> render_click()

    html =
      view
      |> element(~s|button[phx-click="cancel_subscription_oauth"]|)
      |> render_click()

    refute html =~ "https://cursor.com/loginDeepControl"
  end

  test "provider forms offer one chat completions type", %{conn: conn} do
    :ok =
      ModelConfig.add_provider("chat-provider", %{
        "name" => "Chat provider",
        "api" => "openai-chat-completions",
        "baseUrl" => "https://example.test/v1",
        "models" => []
      })

    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view |> element(~s|button[phx-click="open_add_provider"]|) |> render_click()

    assert has_element?(
             view,
             ~s|select[name="add_provider[api]"] option[value="openai-chat-completions"]|
           )

    refute has_element?(
             view,
             ~s|select[name="add_provider[api]"] option[value="openai-compatible"]|
           )

    refute has_element?(view, ~s|select[name="add_provider[api]"] option[value="custom"]|)
    view |> element(~s|button[phx-click="close_add_provider"]|) |> render_click()

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="chat-provider"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="open_edit_provider"][phx-value-id="chat-provider"]|)
    |> render_click()

    assert has_element?(
             view,
             ~s|select[name="edit_provider[api]"] option[value="openai-chat-completions"][selected]|
           )

    refute has_element?(
             view,
             ~s|select[name="edit_provider[api]"] option[value="openai-compatible"]|
           )

    refute has_element?(view, ~s|select[name="edit_provider[api]"] option[value="custom"]|)

    render_submit(view, "submit_edit_provider", %{"edit_provider" => %{"name" => "Updated"}})
    config = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode!()
    assert get_in(config, ["providers", "chat-provider", "api"]) == "openai-chat-completions"
  end

  test "editing provider preserves api type when submit params are partial", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    view
    |> element(~s|button[phx-click="open_edit_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    html = render(view)
    assert html =~ ~s(phx-click-away="close_edit_provider")
    refute html =~ ~s(phx-click="noop")
    refute html =~ "env:OPENAI_API_KEY"
    refute html =~ "env:VAR"

    render_submit(view, "submit_edit_provider", %{
      "edit_provider" => %{"name" => "StepFun Updated"}
    })

    {:ok, config} =
      ModelConfig.config_file_path()
      |> File.read()
      |> then(fn {:ok, json} -> Handbean.JSON.decode(json) end)

    provider = get_in(config, ["providers", "stepfun"])
    assert provider["name"] == "StepFun Updated"
    assert provider["api"] == "stepfun-step-plan"
    assert provider["baseUrl"] == "https://api.stepfun.com/step_plan/v1"
    assert provider["apiKey"] == "env:OPENAI_API_KEY"
  end

  test "model toggle hides a model from the picker and keeps the row", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    view
    |> element(~s|input[phx-click="toggle_model_enabled"][phx-value-id="step-router-v1"]|)
    |> render_click()

    html = render(view)
    assert html =~ "step-router-v1"
    assert html =~ "is-disabled"

    {:ok, stored} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()
    model = get_in(stored, ["providers", "stepfun", "models", Access.at(0)])
    assert model["enabled"] == false

    view
    |> element(~s|input[phx-click="toggle_model_enabled"][phx-value-id="step-router-v1"]|)
    |> render_click()

    {:ok, stored} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()
    model = get_in(stored, ["providers", "stepfun", "models", Access.at(0)])
    assert model["enabled"] == true

    view
    |> element(~s|input[phx-click="toggle_model_enabled"][phx-value-id="step-5-preview"]|)
    |> render_click(%{"id" => "step-5-preview"})

    html = render(view)
    assert html =~ "step-5-preview"
    assert html =~ "stepfun"
    refute html =~ "选择左侧供应商查看详情"
  end

  test "disable all turns off every model for the selected provider and keeps the rows", %{
    conn: conn
  } do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="stepfun"]|)
    |> render_click()

    assert has_element?(view, ~s|button[phx-click="disable_all_models"]|)

    view
    |> element(~s|button[phx-click="disable_all_models"]|)
    |> render_click()

    html = render(view)
    assert html =~ "step-router-v1"
    assert html =~ "step-5-preview"
    refute has_element?(view, ~s|button[phx-click="disable_all_models"]|)

    {:ok, stored} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()
    models = get_in(stored, ["providers", "stepfun", "models"])
    assert Enum.all?(models, &(&1["enabled"] == false))

    view
    |> element(~s|input[phx-click="toggle_model_enabled"][phx-value-id="step-5-preview"]|)
    |> render_click(%{"id" => "step-5-preview"})

    {:ok, stored} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()

    enabled =
      get_in(stored, ["providers", "stepfun", "models"]) |> Enum.filter(&(&1["enabled"] != false))

    assert Enum.map(enabled, & &1["id"]) == ["step-5-preview"]
  end

  test "catalog prices fill unpriced rows without another model refresh", %{conn: conn} do
    path = ModelConfig.config_file_path()

    File.write!(
      path,
      Handbean.JSON.encode!(%{
        "defaultProvider" => "cursor",
        "providers" => %{
          "cursor" => %{
            "name" => "Cursor",
            "api" => "cursor-agent",
            "models" => [
              %{
                "id" => "gpt-5.3-codex-low-fast",
                "name" => "Codex 5.3 Low Fast",
                "input" => ["text"]
              },
              %{"id" => "claude-opus-4.6", "name" => "Claude Opus 4.6", "input" => ["text"]},
              %{"id" => "composer-2.5", "name" => "Composer 2.5", "input" => ["text"]}
            ]
          }
        }
      })
    )

    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="select_provider"][phx-value-id="cursor"]|)
    |> render_click()

    html = render_async(view, 5_000)
    assert html =~ "in 1.75 / out 14"
    assert html =~ "in 5 / out 25"
    assert html =~ "composer-2.5"
  end

  test "adding an Ollama Cloud subscription fetches the cloud catalog", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="open_add_provider"]|)
    |> render_click()

    render_change(view, "update_add_provider", %{
      "add_provider" => %{"id" => "ollama_cloud", "api_key" => "env:OLLAMA_API_KEY"}
    })

    html = render(view)
    assert html =~ ~s(value="Ollama")
    assert html =~ ~s(value="https://ollama.com/v1")
    assert html =~ "Ollama Cloud"

    render_submit(view, "submit_add_provider", %{
      "add_provider" => %{"id" => "ollama", "api_key" => "env:OLLAMA_API_KEY"}
    })

    html = render_async(view, 5_000)
    assert html =~ "Fetched"

    {:ok, config} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()
    provider = get_in(config, ["providers", "ollama"])

    assert provider["baseUrl"] == "https://ollama.com/v1"
    assert provider["api"] == "ollama-cloud"
    assert provider["provider"] == "ollama"
    assert Enum.any?(provider["models"], &(&1["id"] == "gemma4:31b"))
  end

  test "adding an OpenCode Go subscription fetches the subscription catalog", %{conn: conn} do
    {:ok, view, _html} =
      live_isolated(conn, HandbeanWeb.AvailableModelsLive, session: %{"embedded" => "true"})

    view
    |> element(~s|button[phx-click="open_add_provider"]|)
    |> render_click()

    render_change(view, "update_add_provider", %{
      "add_provider" => %{"id" => "opencode_go", "api_key" => "env:OPENCODE_GO_API_KEY"}
    })

    html = render(view)
    assert html =~ ~s(value="OpenCode Go")
    assert html =~ ~s(value="https://opencode.ai/zen/go/v1")

    render_submit(view, "submit_add_provider", %{
      "add_provider" => %{"id" => "opencode-go", "api_key" => "oc-test-key"}
    })

    html = render_async(view, 5_000)
    assert html =~ "Fetched"

    {:ok, config} = ModelConfig.config_file_path() |> File.read!() |> Handbean.JSON.decode()
    provider = get_in(config, ["providers", "opencode-go"])

    assert provider["baseUrl"] == "https://opencode.ai/zen/go/v1"
    assert provider["api"] == "opencode-go"
    assert provider["provider"] == "opencode-go"
    assert Enum.any?(provider["models"], &(&1["id"] == "remote-model"))
  end

  defp isolate_sigil_home! do
    old_home = System.get_env("HOME")

    home_dir =
      Path.join(
        System.tmp_dir!(),
        "sigil_available_models_home_#{System.unique_integer([:positive])}"
      )

    System.put_env("HOME", home_dir)

    models_path = Path.join(home_dir, ".handbean/models.json")
    System.put_env("HANDBEAN_MODELS_FILE", models_path)

    on_exit(fn ->
      if old_home, do: System.put_env("HOME", old_home), else: System.delete_env("HOME")
      System.delete_env("HANDBEAN_MODELS_FILE")
      if File.exists?(home_dir), do: File.rm_rf!(home_dir)
    end)

    home_dir
  end

  defp write_test_models_config(path) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Handbean.JSON.encode!(%{
        "defaultProvider" => "stepfun",
        "defaultModel" => "step-router-v1",
        "providers" => %{
          "stepfun" => %{
            "name" => "StepFun",
            "baseUrl" => "https://api.stepfun.com/step_plan/v1",
            "api" => "stepfun-step-plan",
            "provider" => "stepfun",
            "apiKey" => "env:OPENAI_API_KEY",
            "models" => [
              %{
                "id" => "step-router-v1",
                "name" => "Step Router v1",
                "input" => ["text"],
                "contextWindow" => 256_000
              }
            ]
          }
        }
      })
    )
  end
end

defmodule HandbeanWeb.AvailableModelsLiveTest.CatalogReq do
  def get(url, _opts) do
    body =
      if String.contains?(to_string(url), "/api/tags") do
        %{"models" => [%{"name" => "gemma4:31b", "capabilities" => ["completion", "thinking"]}]}
      else
        %{"data" => [%{"id" => "remote-model"}]}
      end

    {:ok, %{status: 200, body: body}}
  end
end
