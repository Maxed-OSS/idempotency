# idempotency for agents

`idempotency` is an Elixir library: an idempotency-key store and Plug for safe
retries of financial mutations. A charge, transfer, or ledger posting submitted
twice applies exactly once. Library-only: no CLI; the machine interface is the
Elixir API and the Plug's HTTP contract.

## Elixir API (canonical)

```elixir
# {:idempotency, "~> 0.1"} in mix.exs deps

fingerprint = :erlang.phash2({:transfer, account_id, amount})

case Idempotency.run("transfer-42", fingerprint, fn ->
       Ledger.post_transfer(account_id, amount)
     end) do
  {:ok, result}                -> result          # applied once, replayed on retries
  {:error, :in_progress}       -> :retry_later    # same key still running
  {:error, {:conflict, stored}} -> :reject        # same key, different fingerprint
end
```

- `Idempotency.Store` (ETS-backed) starts with the app; options: `:name`,
  `:ttl_ms` (default 24h), `:sweep_ms` (default 60s). Pass fingerprint `:any`
  to skip payload matching.

## HTTP contract (Idempotency.Plug)

```elixir
plug Idempotency.Plug,
  store: Idempotency.Store, header: "idempotency-key",
  methods: ~w(POST PUT PATCH), ttl_ms: :timer.hours(24)
```

| situation | behavior |
|---|---|
| no key header | passes through (clients opt in) |
| first request with a key | runs normally; status + body cached on send |
| same key, same body | cached response replayed; header `idempotency-replayed: true` |
| same key, different body | `422 Unprocessable Entity` |
| same key, first still in flight | `409 Conflict` |

These status codes are the error envelope: agents driving an API behind this
Plug should treat 409 as retry-later and 422 as a client bug (key reuse).

## Backs the MCP tool

None. [maxed-mcp](https://github.com/maxed-oss/maxed-mcp) fronts the suite's
data tools; this library is server-side plumbing for the APIs an agent calls.

## Build / test

`mix deps.get`, `mix test`.
