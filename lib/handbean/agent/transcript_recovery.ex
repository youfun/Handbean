defmodule Handbean.Agent.TranscriptRecovery do
  @moduledoc """
  Seals orphaned durable replies and tools after host restart.

  Candidates come from indexed SQLite envelope columns. Recovery never replays
  tools or restores executable approval continuations.
  """

  use GenServer

  require Logger

  alias Handbean.Agent.{Runner, TranscriptPersistence}
  alias Handbean.ConversationTranscriptStore.ConversationStore, as: SQLiteTranscript

  @startup_delay_ms 10_000
  @report_retry_base_ms 1_000
  @report_retry_max_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def run, do: GenServer.call(__MODULE__, :run, :infinity)
  def recover(id), do: GenServer.call(__MODULE__, {:recover, id}, :infinity)

  @doc false
  def retry_delegation_reports do
    if pid = Process.whereis(__MODULE__), do: send(pid, :schedule_delegation_report_retry)
    :ok
  end

  # Kept as a transition API for callers that previously maintained marker
  # files. SQLite unfinished-entry indexes are now the only candidate source.
  def mark(_id), do: :ok
  def clear(_id), do: :ok

  @impl true
  def init(opts) do
    if Keyword.get(opts, :recover_on_start, true) do
      Process.send_after(self(), :recover, @startup_delay_ms)
    end

    {:ok, %{report_round: nil, report_retry_timer: nil, report_retry_attempt: 0}}
  end

  @impl true
  def handle_info(:recover, state) do
    result = recover_all()
    state = if result == :ok, do: recover_delegation_reports(state), else: state
    {:noreply, state}
  end

  def handle_info(:recover_delegation_reports, state) do
    {:noreply, recover_delegation_reports(state)}
  end

  def handle_info(:schedule_delegation_report_retry, state) do
    {:noreply, schedule_report_retry(state)}
  end

  def handle_info(:retry_delegation_reports, state) do
    state = %{state | report_retry_timer: nil}
    {:noreply, recover_delegation_reports(state)}
  end

  def handle_info({:transcript_retry_persisted, id}, state) do
    case recover_orphan(id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("[TranscriptRecovery] retry closure #{id}: #{inspect(reason)}")
    end

    {:noreply, schedule_report_retry(state)}
  end

  @impl true
  def handle_call(:run, _from, state) do
    result = recover_all()
    state = if result == :ok, do: recover_delegation_reports(state), else: state
    {:reply, result, state}
  end

  def handle_call({:recover, id}, _from, state) do
    result = recover_orphan(id)
    state = if result == :ok, do: recover_delegation_reports(state), else: state
    {:reply, result, state}
  end

  defp recover_all do
    result =
      SQLiteTranscript.unfinished_runs()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce_while(:ok, fn {conversation_id, run_ids}, :ok ->
        case recover_runs(conversation_id, run_ids) do
          :ok ->
            {:cont, :ok}

          {:error, reason} ->
            Logger.error("[TranscriptRecovery] #{conversation_id}: #{inspect(reason)}")
            {:halt, {:error, reason}}
        end
      end)

    result
  end

  defp recover_orphan(conversation_id) do
    case Runner.status(conversation_id) do
      {:error, :not_found} ->
        recover_runs(conversation_id, SQLiteTranscript.unfinished_runs(conversation_id))

      _ ->
        :ok
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp recover_runs(conversation_id, run_ids) do
    if active_runner?(conversation_id) do
      :ok
    else
      run_ids
      |> Enum.uniq()
      |> Enum.reduce_while(:ok, fn run_id, :ok ->
        result =
          TranscriptPersistence.handle_event(
            conversation_id,
            {:run_end, %{status: "error", error: "Host stopped before the run completed"}},
            run_id: run_id,
            source: :recovery,
            orphan_recovery?: true
          )

        case result do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp recover_delegation_reports(%{report_round: nil} = state) do
    state = cancel_report_retry_timer(state)

    round = %{
      cutoffs: Handbean.Agent.Delegation.report_recovery_cutoffs(),
      cursors: %{undispatched: 0, pending: 0},
      recheck_needed?: false
    }

    recover_delegation_reports(%{state | report_round: round})
  end

  defp recover_delegation_reports(%{report_round: round} = state) do
    case Handbean.Agent.Delegation.recover_reports(
           cutoffs: round.cutoffs,
           cursors: round.cursors,
           page_size: 50
         ) do
      {:ok, summary} ->
        recheck_needed? = round.recheck_needed? or summary.recheck_needed?

        if summary.done? do
          state = %{state | report_round: nil}

          if recheck_needed?,
            do: schedule_report_retry(state),
            else: %{state | report_retry_attempt: 0}
        else
          Process.send_after(self(), :recover_delegation_reports, 0)

          %{
            state
            | report_round: %{round | cursors: summary.cursors, recheck_needed?: recheck_needed?}
          }
        end

      {:error, reason} ->
        Logger.error("[TranscriptRecovery] delegation reports: #{inspect(reason)}")
        state |> Map.put(:report_round, nil) |> schedule_report_retry()
    end
  end

  defp schedule_report_retry(%{report_retry_timer: timer} = state) when is_reference(timer),
    do: state

  defp schedule_report_retry(state) do
    exponent = min(state.report_retry_attempt, 6)
    delay = min(@report_retry_base_ms * Integer.pow(2, exponent), @report_retry_max_ms)
    timer = Process.send_after(self(), :retry_delegation_reports, delay)

    %{state | report_retry_timer: timer, report_retry_attempt: state.report_retry_attempt + 1}
  end

  defp cancel_report_retry_timer(%{report_retry_timer: timer} = state) when is_reference(timer) do
    Process.cancel_timer(timer)
    %{state | report_retry_timer: nil}
  end

  defp cancel_report_retry_timer(state), do: state

  defp active_runner?(conversation_id) do
    case Runner.status(conversation_id) do
      {:error, :not_found} -> false
      _ -> true
    end
  catch
    :exit, _reason -> false
  end
end
