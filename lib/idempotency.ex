defmodule Idempotency do
  @moduledoc """
  Idempotency-key store and Plug for safe retries of financial mutations.

  Network clients retry. A payment, a transfer, or a ledger posting that is
  submitted twice because of a timeout or a dropped connection must apply once
  and only once. `Idempotency` gives you a small, dependency-light toolkit to
  guarantee that:

    * `Idempotency.Store` - an ETS-backed key store with at-most-once apply,
      cached results, request fingerprinting, and per-entry TTL.
    * `Idempotency.Plug` - a Plug that reads an idempotency key from a request
      header, replays the cached response for a repeated key, and rejects a
      reused key whose body differs.

  ## Quick start

      # Protect a function so its side effect runs at most once per key.
      Idempotency.run("transfer-42", request_fingerprint, fn ->
        Ledger.post_transfer(amount)
      end)

  See `Idempotency.Store` and `Idempotency.Plug` for the full API.
  """

  alias Idempotency.Store

  @doc """
  Runs `fun` under the protection of `key` against the default store.

  Delegates to `Idempotency.Store.run/4`. See that function for the full
  contract and return values.
  """
  @spec run(Store.key(), Store.fingerprint(), (-> term())) ::
          {:ok, term()}
          | {:error, :in_progress}
          | {:error, {:conflict, Store.fingerprint()}}
  def run(key, fingerprint, fun) when is_function(fun, 0) do
    Store.run(Store, key, fingerprint, fun)
  end
end
