defmodule Idempotency.Store do
  @moduledoc """
  An in-memory idempotency-key store backed by ETS with per-entry TTL.

  The store records the lifecycle of an idempotent operation so that a key
  submitted more than once applies its side effect at most once. Each entry
  moves through three states:

    * `:in_progress` - a worker has claimed the key and is executing.
    * `:completed`   - the operation finished; its result is cached.
    * (absent)       - the key was never seen, or its TTL elapsed.

  Entries carry a request fingerprint so that reusing a key with a different
  request body is reported as a conflict rather than silently replaying the
  old result. This protects financial mutations where the same key must always
  mean the same operation.
  """

  use GenServer

  @type key :: term()
  @type fingerprint :: term()
  @type entry :: %{
          state: :in_progress | :completed,
          fingerprint: fingerprint(),
          result: term(),
          inserted_at: integer(),
          expires_at: integer()
        }

  # Default time-to-live for an entry, in milliseconds (24 hours).
  @default_ttl_ms 24 * 60 * 60 * 1000
  # How often expired entries are swept from the table, in milliseconds.
  @default_sweep_ms 60 * 1000

  # Client API

  @doc """
  Starts the store.

  ## Options

    * `:name`      - registered process name (default `#{inspect(__MODULE__)}`).
    * `:ttl_ms`    - default entry lifetime in milliseconds.
    * `:sweep_ms`  - interval between expiry sweeps in milliseconds.
  """
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Atomically claims `key` for a new operation.

  Returns:

    * `{:ok, :claimed}` - the caller now owns the key and should run the work,
      then call `complete/4` (or `release/2` on failure).
    * `{:in_progress, fingerprint}` - another caller already holds the key.
    * `{:completed, result}` - the operation already ran; replay this result.
    * `{:conflict, stored_fingerprint}` - the key exists with a different
      request fingerprint.

  `fingerprint` is any term that uniquely describes the request payload.
  Pass `:any` to skip fingerprint matching.
  """
  @spec claim(GenServer.server(), key(), fingerprint(), keyword()) ::
          {:ok, :claimed}
          | {:in_progress, fingerprint()}
          | {:completed, term()}
          | {:conflict, fingerprint()}
  def claim(server \\ __MODULE__, key, fingerprint \\ :any, opts \\ []) do
    GenServer.call(server, {:claim, key, fingerprint, opts})
  end

  @doc """
  Marks a claimed `key` as completed and caches `result`.

  The `fingerprint` must match the one used at `claim/4` time (unless `:any`
  was used). Returns `{:ok, result}` on success or `{:error, :not_claimed}`
  if the key is not currently in progress.
  """
  @spec complete(GenServer.server(), key(), term(), fingerprint()) ::
          {:ok, term()} | {:error, :not_claimed}
  def complete(server \\ __MODULE__, key, result, fingerprint \\ :any) do
    GenServer.call(server, {:complete, key, result, fingerprint})
  end

  @doc """
  Releases a claimed `key` without recording a result.

  Use this when the operation failed and you want a later retry to be able to
  claim the key again. Returns `:ok`.
  """
  @spec release(GenServer.server(), key()) :: :ok
  def release(server \\ __MODULE__, key) do
    GenServer.call(server, {:release, key})
  end

  @doc """
  Looks up the current entry for `key`.

  Returns `{:ok, entry}` or `:error` if absent or expired.
  """
  @spec fetch(GenServer.server(), key()) :: {:ok, entry()} | :error
  def fetch(server \\ __MODULE__, key) do
    GenServer.call(server, {:fetch, key})
  end

  @doc """
  Runs `fun` under the protection of `key`, applying its side effect at most
  once for a given fingerprint.

  On the first call the function runs and its return value is cached. Repeated
  calls with the same key replay the cached value without running `fun` again.
  A concurrent call while the first is still running returns `{:error,
  :in_progress}`. A call with a mismatched fingerprint returns `{:error,
  {:conflict, stored_fingerprint}}`. If `fun` raises, the key is released so a
  retry can proceed, and the error is re-raised.

  Returns `{:ok, result}` or one of the error tuples above.
  """
  @spec run(GenServer.server(), key(), fingerprint(), (-> term())) ::
          {:ok, term()}
          | {:error, :in_progress}
          | {:error, {:conflict, fingerprint()}}
  def run(server \\ __MODULE__, key, fingerprint, fun) when is_function(fun, 0) do
    case claim(server, key, fingerprint) do
      {:ok, :claimed} ->
        try do
          result = fun.()
          complete(server, key, result, fingerprint)
        rescue
          exception ->
            release(server, key)
            reraise(exception, __STACKTRACE__)
        end

      {:completed, result} ->
        {:ok, result}

      {:in_progress, _fp} ->
        {:error, :in_progress}

      {:conflict, stored} ->
        {:error, {:conflict, stored}}
    end
  end

  # Server callbacks

  @impl true
  def init(opts) do
    table = :ets.new(:idempotency_entries, [:set, :private])

    state = %{
      table: table,
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms)
    }

    schedule_sweep(state.sweep_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:claim, key, fingerprint, opts}, _from, state) do
    now = now_ms()

    case live_entry(state, key, now) do
      nil ->
        ttl = Keyword.get(opts, :ttl_ms, state.ttl_ms)

        entry = %{
          state: :in_progress,
          fingerprint: fingerprint,
          result: nil,
          inserted_at: now,
          expires_at: now + ttl
        }

        :ets.insert(state.table, {key, entry})
        {:reply, {:ok, :claimed}, state}

      %{state: :in_progress, fingerprint: stored} = _entry ->
        if fingerprint_match?(stored, fingerprint) do
          {:reply, {:in_progress, stored}, state}
        else
          {:reply, {:conflict, stored}, state}
        end

      %{state: :completed, fingerprint: stored, result: result} ->
        if fingerprint_match?(stored, fingerprint) do
          {:reply, {:completed, result}, state}
        else
          {:reply, {:conflict, stored}, state}
        end
    end
  end

  @impl true
  def handle_call({:complete, key, result, fingerprint}, _from, state) do
    now = now_ms()

    case live_entry(state, key, now) do
      %{state: :in_progress, fingerprint: stored} = entry ->
        if fingerprint_match?(stored, fingerprint) do
          updated = %{entry | state: :completed, result: result}
          :ets.insert(state.table, {key, updated})
          {:reply, {:ok, result}, state}
        else
          {:reply, {:error, :not_claimed}, state}
        end

      _other ->
        {:reply, {:error, :not_claimed}, state}
    end
  end

  @impl true
  def handle_call({:release, key}, _from, state) do
    now = now_ms()

    case live_entry(state, key, now) do
      %{state: :in_progress} ->
        :ets.delete(state.table, key)
        {:reply, :ok, state}

      _other ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_call({:fetch, key}, _from, state) do
    case live_entry(state, key, now_ms()) do
      nil -> {:reply, :error, state}
      entry -> {:reply, {:ok, entry}, state}
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep_expired(state)
    schedule_sweep(state.sweep_ms)
    {:noreply, state}
  end

  # Helpers

  defp live_entry(state, key, now) do
    case :ets.lookup(state.table, key) do
      [{^key, entry}] ->
        if entry.expires_at > now do
          entry
        else
          :ets.delete(state.table, key)
          nil
        end

      [] ->
        nil
    end
  end

  defp sweep_expired(state) do
    now = now_ms()

    :ets.foldl(
      fn {key, entry}, acc ->
        if entry.expires_at <= now, do: [key | acc], else: acc
      end,
      [],
      state.table
    )
    |> Enum.each(&:ets.delete(state.table, &1))
  end

  defp fingerprint_match?(_stored, :any), do: true
  defp fingerprint_match?(:any, _given), do: true
  defp fingerprint_match?(stored, given), do: stored == given

  defp schedule_sweep(sweep_ms), do: Process.send_after(self(), :sweep, sweep_ms)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
