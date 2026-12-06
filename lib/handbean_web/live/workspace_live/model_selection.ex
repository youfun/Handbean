defmodule HandbeanWeb.WorkspaceLive.ModelSelection do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]

  alias Handbean.Agent.{RunOpts, Runner}
  alias Handbean.Settings
  alias HandbeanWeb.WorkspaceLive.ConversationState
  alias HandbeanWeb.WorkspaceLive.StatusProjection

  require Logger

  def state_opts do
    [
      model_display_name: &model_display_name/2,
      sync_reasoning_for_conversation: &sync_reasoning_for_conversation/3,
      update_status: &StatusProjection.maybe_update_status/2,
      load_effective_settings: &load_effective_settings/1
    ]
  end

  def switching_opts do
    state_opts()
    |> Keyword.take([:model_display_name, :update_status])
    |> Keyword.put(:initialize_model, &initialize_conversation_model/1)
  end

  def boot(workspace_root) do
    _ = Handbean.Agent.ModelConfig.ensure_config()
    available = Handbean.Agent.ModelConfig.available_models_for_workspace(workspace_root)

    selected =
      Handbean.Agent.ModelConfig.default_model_for_workspace(workspace_root) ||
        (List.first(available) && List.first(available).id)

    entry = model_entry_for(selected, available)

    %{
      available_models: available,
      selected_model: selected,
      selected_reasoning_level: Handbean.Agent.Reasoning.default_level(entry),
      available_reasoning_levels: Handbean.Agent.Reasoning.supported_levels(entry),
      status_model: model_display_name(selected, available)
    }
  end

  def select(socket, model) do
    case transition(socket, model, nil) do
      {:ok, socket} -> socket
      {:error, socket} -> socket
    end
  end

  def select_reasoning(socket, level) do
    case transition(socket, socket.assigns.selected_model, level) do
      {:ok, socket} -> socket
      {:error, socket} -> socket
    end
  end

  def select_from_sheet(socket, model) do
    socket
    |> select(model)
    |> assign(:show_model_sheet, false)
  end

  def select_reasoning_from_sheet(socket, level) do
    socket
    |> select_reasoning(level)
    |> assign(:show_reasoning_sheet, false)
  end

  def refresh(socket), do: reload_workspace_models(socket)

  def apply_submitted(socket, %{"_target" => target} = params)
      when target in [["model"], ["reasoning"], "model", "reasoning"] do
    model = submitted_value(params, "model", socket.assigns.selected_model)
    reasoning = submitted_value(params, "reasoning", nil)

    case transition(socket, model, reasoning) do
      {:ok, socket} -> socket
      {:error, socket} -> socket
    end
  end

  def apply_submitted(socket, _params), do: socket

  def prepare_submission(socket, _params, message) do
    case parse_model_command(message) do
      {true, remaining, command_model} ->
        message = remaining || ""

        case transition(
               socket,
               command_model,
               socket.assigns.selected_reasoning_level
             ) do
          {:ok, socket} -> {:ok, socket, message}
          {:error, socket} -> {:error, socket}
        end

      {false, _remaining, _command_model} ->
        {:ok, socket, message}
    end
  end

  def apply_command(socket, message) do
    case prepare_submission(socket, %{}, message) do
      {:ok, socket, message} -> {socket, message}
      {:error, socket} -> {socket, ""}
    end
  end

  def apply_effective(socket), do: apply_effective_model_ai_settings(socket)

  def apply_runtime_selection(socket, payload) when is_map(payload) do
    model = payload[:model_ref] || payload["model_ref"]
    reasoning = payload[:reasoning_level] || payload["reasoning_level"]

    if is_binary(model) and Enum.any?(socket.assigns.available_models, &(&1.id == model)) do
      socket =
        socket
        |> assign_model(model)
        |> maybe_assign_model_selection_revision(payload)

      if reasoning in socket.assigns.available_reasoning_levels,
        do: assign(socket, :selected_reasoning_level, reasoning),
        else: socket
    else
      socket
    end
  end

  defp maybe_assign_model_selection_revision(socket, payload) do
    revision = payload[:revision] || payload["revision"]
    if is_integer(revision), do: assign(socket, :model_selection_revision, revision), else: socket
  end

  defp transition(socket, model, reasoning) do
    case socket.assigns[:current_conversation_id] do
      conversation_id when is_binary(conversation_id) ->
        Handbean.ConversationStore.with_model_selection_lock(conversation_id, fn ->
          do_transition(socket, model, reasoning)
        end)

      _draft ->
        do_transition(socket, model, reasoning)
    end
  end

  defp do_transition(socket, model, reasoning) do
    with {:ok, model} <- validate_model(socket, model),
         {:ok, candidate} <- prepare_candidate(socket, model, reasoning),
         {:ok, run_opts} <- selection_run_opts(candidate),
         {:ok, run_state} <- request_active_switch(candidate, run_opts),
         {:ok, candidate} <- persist_idle_selection(socket, candidate, run_state) do
      candidate =
        candidate
        |> adopt_authoritative_selection(run_state)
        |> project_selected_model(run_state)

      if same_socket_selection?(socket, candidate),
        do: {:ok, candidate},
        else: {:ok, ConversationState.sync_conv_to(candidate, persist?: false)}
    else
      {:error, reason} -> {:error, selection_error(socket, reason)}
    end
  end

  defp persist_idle_selection(_socket, candidate, {:running, _status}),
    do: {:ok, candidate}

  defp persist_idle_selection(socket, candidate, run_state)
       when run_state in [:idle, :external_running] do
    case socket.assigns[:current_conversation_id] do
      conversation_id when is_binary(conversation_id) ->
        persist_idle_selection(conversation_id, candidate, 1)

      _draft ->
        {:ok, candidate}
    end
  end

  defp persist_idle_selection(conversation_id, candidate, retries) do
    with {:ok, metadata} <- Handbean.ConversationStore.get_metadata(conversation_id) do
      current_revision = metadata["model_selection_revision"] || 0

      if metadata["selected_model"] == candidate.assigns.selected_model and
           metadata["selected_reasoning_level"] == candidate.assigns.selected_reasoning_level do
        {:ok, assign(candidate, :model_selection_revision, current_revision)}
      else
        case Handbean.ConversationStore.update_model_selection(
               conversation_id,
               candidate.assigns.selected_model,
               candidate.assigns.selected_reasoning_level,
               current_revision
             ) do
          {:ok, updated} ->
            {:ok,
             assign(candidate, :model_selection_revision, updated["model_selection_revision"])}

          {:error, {:stale_model_selection, _revision, _metadata}} when retries > 0 ->
            persist_idle_selection(conversation_id, candidate, retries - 1)

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  defp same_socket_selection?(left, right) do
    left.assigns.selected_model == right.assigns.selected_model and
      left.assigns.selected_reasoning_level == right.assigns.selected_reasoning_level and
      left.assigns[:model_selection_revision] == right.assigns[:model_selection_revision]
  end

  defp validate_model(socket, model) when is_binary(model) do
    if Enum.any?(socket.assigns.available_models, &(&1.id == model)),
      do: {:ok, model},
      else: {:error, :model_unavailable}
  end

  defp validate_model(_socket, _model), do: {:error, :model_unavailable}

  defp prepare_candidate(socket, model, reasoning) do
    candidate = assign_model(socket, model)
    levels = candidate.assigns.available_reasoning_levels

    cond do
      reasoning in [nil, ""] ->
        {:ok, candidate}

      reasoning in levels ->
        {:ok, assign(candidate, :selected_reasoning_level, reasoning)}

      true ->
        {:ok, candidate}
    end
  end

  defp submitted_value(params, key, fallback) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> value
      _ -> fallback
    end
  end

  defp assign_model(socket, model) do
    socket
    |> assign(:selected_model, model)
    |> sync_reasoning_for_model(model)
  end

  defp adopt_authoritative_selection(socket, {:running, status}) do
    selection = status[:pending_model_switch] || status[:active_model]

    case selection do
      %{model_ref: model_ref} = selected when is_binary(model_ref) ->
        socket =
          socket
          |> assign_model(model_ref)
          |> maybe_assign_model_selection_revision(selected)

        reasoning = selected[:reasoning_level]

        if reasoning in socket.assigns.available_reasoning_levels,
          do: assign(socket, :selected_reasoning_level, reasoning),
          else: socket

      _missing ->
        socket
    end
  end

  defp adopt_authoritative_selection(socket, _run_state), do: socket

  defp project_selected_model(socket, {:running, status}) do
    display = model_display_name(socket.assigns.selected_model, socket.assigns.available_models)
    pending = status[:pending_model_switch]

    StatusProjection.update_status(socket, %{
      future_model: display,
      model_switch_revision: status[:model_switch_revision] || 0,
      pending_model_revision: pending && pending[:revision]
    })
  end

  defp project_selected_model(socket, run_state) when run_state in [:idle, :external_running] do
    display = model_display_name(socket.assigns.selected_model, socket.assigns.available_models)

    overrides = %{
      future_model: display,
      model_switch_revision: socket.assigns[:model_selection_revision] || 0,
      pending_model: nil,
      pending_model_revision: nil
    }

    overrides =
      if run_state == :idle,
        do: Map.merge(overrides, %{model: display, active_model: display}),
        else: overrides

    StatusProjection.update_status(socket, overrides)
  end

  def maybe_assign_submitted_model(socket, %{"model" => model}) when is_binary(model) do
    if Enum.any?(socket.assigns.available_models, &(&1.id == model)) do
      socket
      |> assign(:selected_model, model)
      |> sync_reasoning_for_model(model)
    else
      socket
    end
  end

  def maybe_assign_submitted_model(socket, _params), do: socket

  def maybe_assign_submitted_reasoning(socket, %{"reasoning" => reasoning})
      when is_binary(reasoning) do
    if reasoning in socket.assigns.available_reasoning_levels do
      assign(socket, :selected_reasoning_level, reasoning)
    else
      socket
    end
  end

  def maybe_assign_submitted_reasoning(socket, _params), do: socket

  def reload_free_models(socket) do
    available = Handbean.Agent.ModelConfig.all_global_models()
    settings = Handbean.Settings.global_model_ai()

    selected =
      cond do
        settings.default_model && Enum.any?(available, &(&1.id == settings.default_model)) ->
          settings.default_model

        socket.assigns.selected_model &&
            Enum.any?(available, &(&1.id == socket.assigns.selected_model)) ->
          socket.assigns.selected_model

        true ->
          available |> List.first() |> then(&if(&1, do: &1.id))
      end

    socket
    |> assign(:available_models, available)
    |> assign(:selected_model, selected)
    |> assign(:effective_settings, settings)
    |> sync_reasoning_for_model(selected)
    |> update_selected_status(model_display_name(selected, available))
  end

  def reload_workspace_models(socket) do
    if ConversationState.free_chat?(socket) do
      reload_free_models(socket)
    else
      reload_workspace_models_for_path(socket)
    end
  end

  def load_workspace_available_models(socket) do
    workspace_root =
      case socket.assigns[:workspace_path] do
        path when is_binary(path) and path != "" ->
          path

        _ ->
          case Handbean.WorkspaceStore.get(socket.assigns.current_workspace_id) do
            {:ok, ws} -> ws["path"]
            {:error, _} -> Handbean.Workspace.root()
          end
      end

    available =
      Handbean.Agent.ModelConfig.available_models_for_workspace(workspace_root,
        checkout_path: ConversationState.current_checkout_path(socket)
      )

    assign(socket, :available_models, available)
  end

  def reload_workspace_models_for_path(socket) do
    workspace_root =
      case socket.assigns[:workspace_path] do
        path when is_binary(path) and path != "" ->
          path

        _ ->
          case Handbean.WorkspaceStore.get(socket.assigns.current_workspace_id) do
            {:ok, ws} -> ws["path"]
            {:error, _} -> Handbean.Workspace.root()
          end
      end

    available =
      Handbean.Agent.ModelConfig.available_models_for_workspace(workspace_root,
        checkout_path: ConversationState.current_checkout_path(socket)
      )

    current_model = socket.assigns.selected_model

    selected =
      if current_model && Enum.any?(available, &(&1.id == current_model)) do
        current_model
      else
        nil
      end

    socket
    |> assign(:available_models, available)
    |> assign(:selected_model, selected)
    |> sync_reasoning_for_model(selected)
    |> update_selected_status(model_display_name(selected, available))
    |> maybe_sync_selected_model_to_conversation()
  end

  def reload_workspace_counts(socket, opts \\ []) do
    if ConversationState.free_chat?(socket) do
      assign(socket, :mcp_count, 0) |> assign(:skills_count, 0)
    else
      reload_workspace_counts_for_path(socket, opts)
    end
  end

  def reload_workspace_counts_for_path(socket, opts \\ []) do
    workspace_root = ConversationState.current_workspace_path(socket)
    checkout_root = ConversationState.current_checkout_path(socket)

    mcp_count =
      case Handbean.MCP.ConfigLoader.load(project: workspace_root) do
        {:ok, config} -> map_size(config.servers)
      end

    skills_count =
      case Keyword.fetch(opts, :skills_count) do
        {:ok, count} when is_integer(count) ->
          count

        :error ->
          if is_binary(checkout_root),
            do: length(Handbean.Skills.Loader.load(workspace: checkout_root).skills),
            else: 0
      end

    socket
    |> assign(:mcp_count, mcp_count)
    |> assign(:skills_count, skills_count)
  end

  def sync_reasoning_for_model(socket, model_id) do
    model_entry = model_entry_for(model_id, socket.assigns.available_models)
    levels = Handbean.Agent.Reasoning.supported_levels(model_entry)
    current = Map.get(socket.assigns, :selected_reasoning_level)

    selected =
      if current in levels do
        current
      else
        Handbean.Agent.Reasoning.default_level(model_entry)
      end

    socket
    |> assign(:available_reasoning_levels, levels)
    |> assign(:selected_reasoning_level, selected)
  end

  def sync_reasoning_for_conversation(socket, conv, model_id) do
    model_entry = model_entry_for(model_id, Map.get(socket.assigns, :available_models, []))
    levels = Handbean.Agent.Reasoning.supported_levels(model_entry)
    stored = ConversationState.conv_value(conv, "selected_reasoning_level", nil)

    selected =
      if stored in levels do
        stored
      else
        Handbean.Agent.Reasoning.default_level(model_entry)
      end

    socket
    |> assign(:available_reasoning_levels, levels)
    |> assign(:selected_reasoning_level, selected)
  end

  def maybe_sync_selected_model_to_conversation(socket) do
    conv = ConversationState.current_conv_map(socket)
    conversation_id = socket.assigns[:current_conversation_id]

    if ConversationState.conv_value(conv, "selected_model", nil) == socket.assigns.selected_model or
         not is_binary(conversation_id) do
      socket
    else
      case Handbean.ConversationStore.with_model_selection_lock(conversation_id, fn ->
             persist_idle_selection(conversation_id, socket, 1)
           end) do
        {:ok, persisted} -> ConversationState.sync_conv_to(persisted, persist?: false)
        {:error, reason} -> selection_error(socket, reason)
      end
    end
  end

  def model_entry_for(nil, _available), do: %{}

  def model_entry_for(composite_id, available) do
    Enum.find(available, &(&1.id == composite_id || Map.get(&1, :model_id) == composite_id)) ||
      %{}
  end

  def model_display_name(nil, _available), do: "None"

  def model_display_name(composite_id, available) do
    case Enum.find(available, &(&1.id == composite_id || Map.get(&1, :model_id) == composite_id)) do
      nil ->
        composite_id

      %{provider_id: provider_id} = entry ->
        siblings = Enum.filter(available, &(&1.provider_id == entry.provider_id))
        "#{provider_display_name(provider_id)} / #{model_option_label(entry, siblings)}"

      %{display_name: display_name} ->
        display_name
    end
  end

  def models_by_provider(models) do
    models
    |> Enum.group_by(& &1.provider_id)
    |> Enum.sort_by(fn {provider_id, _models} -> provider_display_name(provider_id) end)
  end

  def provider_display_name(nil), do: "Unknown"
  def provider_display_name(provider_id), do: provider_id

  def model_option_label(model, models \\ []) do
    name = label_name(model)

    case distinguishing_label(model, name, models) do
      nil -> name
      suffix -> "#{name} #{suffix}"
    end
  end

  def label_name(model) do
    cond do
      is_binary(model.name) and model.name != "" -> model.name
      is_binary(model.model_id) and model.model_id != "" -> model.model_id
      true -> model.id
    end
  end

  def distinguishing_label(model, name, models) do
    id = model_identity(model)

    collisions =
      Enum.filter(models, fn other ->
        label_name(other) == name and model_identity(other) != id
      end)

    if collisions == [] do
      nil
    else
      tokens = id_tokens(id)

      extra =
        Enum.reject(tokens, fn token ->
          Enum.all?(collisions, &(token in id_tokens(model_identity(&1))))
        end)

      cond do
        extra == [] -> nil
        extra == tokens -> "(#{id_tail(id)})"
        true -> Enum.map_join(extra, " ", &humanize_id_token/1)
      end
    end
  end

  def model_identity(model) do
    if is_binary(model.model_id) and model.model_id != "", do: model.model_id, else: model.id
  end

  def id_tail(id) do
    id |> to_string() |> String.split("/") |> List.last()
  end

  def id_tokens(id) do
    id_tail(id)
    |> String.split("-")
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.downcase/1)
  end

  def humanize_id_token("fast"), do: "Fast"
  def humanize_id_token("max"), do: "Max"
  def humanize_id_token("thinking"), do: "Thinking"
  def humanize_id_token("1m"), do: "1M"
  def humanize_id_token(token), do: String.capitalize(token)

  def model_empty_message(workspace_root) do
    case Handbean.Agent.ModelConfig.global_config_status() do
      :ok ->
        case Handbean.Agent.ModelConfig.load_workspace_policy(workspace_root) do
          {:ok, _policy} -> "No allowed models configured for this workspace"
          {:error, _reason} -> "Workspace model policy is invalid"
          :unrestricted -> "Configure models before sending"
        end

      {:error, _reason} ->
        "Configure models before sending"
    end
  end

  def parse_model_command(message) when is_binary(message) do
    case String.split(message, ~r/\s+/, parts: 3) do
      ["/model", model_id] ->
        {true, nil, model_id}

      ["/model", model_id, rest] ->
        {true, rest, model_id}

      _ ->
        {false, nil, nil}
    end
  end

  def load_effective_settings(socket) do
    if ConversationState.free_chat?(socket) do
      assign(socket, :effective_settings, Handbean.Settings.global_model_ai())
    else
      load_workspace_effective_settings(socket)
    end
  end

  def load_workspace_effective_settings(socket) do
    workspace_path = ConversationState.current_workspace_path(socket)

    if is_nil(workspace_path) or workspace_path == "" do
      Logger.warning(
        "[WorkspaceLive] load_effective_settings: workspace_path is nil/empty, skipping"
      )

      assign(socket, :effective_settings, Handbean.Settings.ModelAISettings.defaults())
    else
      case Settings.fetch_effective_model_ai(workspace_path) do
        {:ok, effective} ->
          assign(socket, :effective_settings, effective)

        {:error, reason} ->
          Logger.error("[WorkspaceLive] load_effective_settings failed: #{inspect(reason)}")
          assign(socket, :effective_settings, Handbean.Settings.ModelAISettings.defaults())
      end
    end
  end

  def initialize_conversation_model(socket) do
    if ConversationState.free_chat?(socket) do
      reload_free_models(socket)
    else
      initialize_workspace_conversation_model(socket)
    end
  end

  def initialize_workspace_conversation_model(socket) do
    workspace_path = ConversationState.current_workspace_path(socket)

    available =
      Handbean.Agent.ModelConfig.available_models_for_workspace(workspace_path,
        checkout_path: ConversationState.current_checkout_path(socket)
      )

    socket
    |> assign(:available_models, available)
    |> load_effective_settings()
    |> apply_effective_model_ai_settings()
  end

  def apply_effective_model_ai_settings(socket) do
    effective = socket.assigns.effective_settings
    available = socket.assigns.available_models

    selected_model =
      cond do
        effective && effective.default_model &&
            Enum.any?(available, &(&1.id == effective.default_model)) ->
          effective.default_model

        socket.assigns.selected_model &&
            Enum.any?(available, &(&1.id == socket.assigns.selected_model)) ->
          socket.assigns.selected_model

        true ->
          socket.assigns.selected_model
      end

    socket = assign(socket, :selected_model, selected_model)

    socket =
      if effective && effective.reasoning do
        levels =
          Handbean.Agent.Reasoning.supported_levels(model_entry_for(selected_model, available))

        if effective.reasoning in levels do
          socket
          |> assign(:available_reasoning_levels, levels)
          |> assign(:selected_reasoning_level, effective.reasoning)
        else
          sync_reasoning_for_model(socket, selected_model)
        end
      else
        sync_reasoning_for_model(socket, selected_model)
      end

    update_selected_status(socket, model_display_name(selected_model, available))
  end

  def effective_model_and_reasoning(socket) do
    effective = socket.assigns[:effective_settings]

    model =
      cond do
        socket.assigns.selected_model ->
          socket.assigns.selected_model

        effective && effective.default_model ->
          effective.default_model

        true ->
          nil
      end

    # Conversation picker wins. Global settings only fill in when this
    # conversation has not chosen a level yet. Amp cannot switch mid-thread;
    # Handbean can, so the composer value must reach the next turn.
    reasoning =
      cond do
        is_binary(socket.assigns[:selected_reasoning_level]) and
            socket.assigns.selected_reasoning_level != "" ->
          socket.assigns.selected_reasoning_level

        effective && effective.reasoning ->
          effective.reasoning

        true ->
          Handbean.Settings.ModelAISettings.defaults().reasoning
      end

    {model, reasoning}
  end

  def om_from_effective(nil), do: []

  def om_from_effective(effective) do
    opts = Handbean.Settings.ModelAISettings.to_runtime_opts(effective)
    [om: Keyword.get(opts, :om, %{enabled: false})]
  end

  defp update_selected_status(socket, display) do
    if Map.get(socket.assigns, :running, false) do
      StatusProjection.update_status(socket, %{future_model: display})
    else
      StatusProjection.update_status(socket, %{
        model: display,
        active_model: display,
        future_model: display,
        pending_model: nil
      })
    end
  end

  defp selection_run_opts(socket) do
    {workspace_path, effective} = switch_settings(socket)

    RunOpts.for_selection(
      workspace_path,
      socket.assigns.selected_model,
      socket.assigns.selected_reasoning_level,
      effective,
      checkout_path: ConversationState.current_checkout_path(socket)
    )
  end

  defp request_active_switch(socket, run_opts) do
    request_active_switch(socket, run_opts, current_selection_revision(socket), 2)
  end

  defp request_active_switch(socket, run_opts, expected_revision, attempts) do
    conversation_id = socket.assigns[:current_conversation_id]

    if is_binary(conversation_id) do
      case Runner.status(conversation_id) do
        {:ok, %{running?: true, loop_owner: :cli_agent}} ->
          {:ok, :external_running}

        {:ok, %{running?: true, run_id: run_id} = status} ->
          case request_running_switch(
                 socket,
                 conversation_id,
                 run_id,
                 status,
                 run_opts,
                 expected_revision
               ) do
            {:error, reason}
            when attempts > 0 and
                   (reason in [:not_found, :not_running] or
                      (is_tuple(reason) and elem(reason, 0) == :run_mismatch)) ->
              request_active_switch(socket, run_opts, nil, attempts - 1)

            result ->
              result
          end

        {:ok, %{running?: false}} ->
          {:ok, :idle}

        {:error, reason} when reason in [:not_found, :not_running] ->
          {:ok, :idle}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, :idle}
    end
  end

  defp request_running_switch(
         socket,
         conversation_id,
         run_id,
         status,
         run_opts,
         expected_revision
       ) do
    desired = %{
      model_ref: socket.assigns.selected_model,
      reasoning_level: socket.assigns.selected_reasoning_level
    }

    if selection_matches?(status[:pending_model_switch] || status[:active_model], desired) do
      {:ok, {:running, status}}
    else
      expected_revision = expected_revision || status[:model_switch_revision] || 0

      case Runner.request_model_switch(conversation_id, run_id, %{
             model_ref: desired.model_ref,
             reasoning_level: desired.reasoning_level,
             expected_revision: expected_revision,
             run_opts: run_opts
           }) do
        {:ok, %{status: switch_status}} when switch_status in [:accepted, :cancelled] ->
          authoritative_run_state(conversation_id)

        {:error, {:stale_model_selection, _revision}} ->
          authoritative_run_state(conversation_id)

        {:error, reason} ->
          {:error, reason}

        other ->
          {:error, {:model_switch_rejected, other}}
      end
    end
  end

  defp authoritative_run_state(conversation_id) do
    case Runner.status(conversation_id) do
      {:ok, %{running?: true} = status} -> {:ok, {:running, status}}
      {:ok, %{running?: false}} -> {:ok, :idle}
      {:error, reason} when reason in [:not_found, :not_running] -> {:ok, :idle}
      {:error, reason} -> {:error, reason}
    end
  end

  defp current_selection_revision(socket) do
    status = socket.assigns[:status_info] || %{}

    status[:model_switch_revision] || status[:pending_model_revision] ||
      socket.assigns[:model_selection_revision] || 0
  end

  defp selection_matches?(selection, desired) when is_map(selection) do
    selection[:model_ref] == desired.model_ref and
      selection[:reasoning_level] == desired.reasoning_level
  end

  defp selection_matches?(_selection, _desired), do: false

  defp switch_settings(socket) do
    if ConversationState.free_chat?(socket) do
      {nil, Settings.global_model_ai()}
    else
      path = ConversationState.current_workspace_path(socket)
      {path, Settings.effective_model_ai(path)}
    end
  end

  defp selection_error(socket, reason) do
    Logger.warning("[ModelSelection] selection rejected: #{inspect(reason)}")

    message =
      case reason do
        :model_unavailable -> "Selected model is unavailable"
        :reasoning_level_unavailable -> "Selected reasoning level is unavailable"
        _ -> "Model switch failed: #{inspect(reason)}"
      end

    socket
    |> assign(:composer_error, message)
    |> StatusProjection.update_status(%{status_detail: message})
  end

  def resolve_selected_model(_workspace_path, nil),
    do: {:error, "Configure models before sending"}

  def resolve_selected_model(workspace_path, selected_model) do
    Handbean.Agent.RunOpts.resolve_model(workspace_path, selected_model)
  end

  defdelegate resolve_global_model(selected_model), to: Handbean.Agent.ModelConfig

  def resolve_auto_title_model(socket, _conv) do
    workspace_path = ConversationState.current_workspace_path(socket)

    # Use the resolved model from socket assigns (which may have fallen back
    # to an available model), not the raw conversation store value.
    model_id = socket.assigns[:selected_model]

    case RunOpts.resolve_model(workspace_path, model_id,
           checkout_path: ConversationState.current_checkout_path(socket)
         ) do
      {:ok, provider_config, _resolved_id} ->
        {:ok, provider_config, model_id}

      {:error, reason} ->
        {:error, reason, model_id}
    end
  end
end
