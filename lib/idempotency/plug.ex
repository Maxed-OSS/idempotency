defmodule Idempotency.Plug do
  @moduledoc """
  A Plug that makes mutating HTTP requests safe to retry.

  The plug reads an idempotency key from a request header (default
  `idempotency-key`). The first request carrying a given key is allowed
  through; when the response is sent its status and body are cached against the
  key. A later request with the same key replays that cached response without
  reaching the rest of the pipeline, so the side effect happens once.

  To catch a client that reuses a key for a different payload, the plug stores
  a fingerprint of the request body and rejects a mismatched reuse with
  `422 Unprocessable Entity`. A request that arrives while the first is still
  being processed receives `409 Conflict`.

  Requests without an idempotency key pass through untouched, so you can apply
  the plug broadly and let clients opt in.

  ## Usage

      plug Idempotency.Plug,
        store: Idempotency.Store,
        header: "idempotency-key",
        methods: ~w(POST PUT PATCH),
        ttl_ms: :timer.hours(24)

  ## Options

    * `:store`   - the `Idempotency.Store` server (default `Idempotency.Store`).
    * `:header`  - request header carrying the key (default `"idempotency-key"`).
    * `:methods` - HTTP methods to guard (default `["POST", "PUT", "PATCH"]`).
    * `:ttl_ms`  - lifetime of a cached response, in milliseconds.

  The plug expects the request body to have been read already (for example by
  `Plug.Parsers`) so that the fingerprint reflects the payload.
  """

  @behaviour Plug

  import Plug.Conn

  alias Idempotency.Store

  @default_header "idempotency-key"
  @default_methods ["POST", "PUT", "PATCH"]

  @impl true
  def init(opts) do
    %{
      store: Keyword.get(opts, :store, Store),
      header: Keyword.get(opts, :header, @default_header),
      methods: Keyword.get(opts, :methods, @default_methods),
      ttl_ms: Keyword.get(opts, :ttl_ms)
    }
  end

  @impl true
  def call(conn, config) do
    with true <- conn.method in config.methods,
         [key | _] <- get_req_header(conn, config.header) do
      handle_key(conn, config, key)
    else
      _ -> conn
    end
  end

  defp handle_key(conn, config, key) do
    fingerprint = fingerprint(conn)
    claim_opts = if config.ttl_ms, do: [ttl_ms: config.ttl_ms], else: []

    case Store.claim(config.store, key, fingerprint, claim_opts) do
      {:ok, :claimed} ->
        register_capture(conn, config, key, fingerprint)

      {:completed, %{status: status, body: body, content_type: content_type}} ->
        conn
        |> put_resp_content_type(content_type)
        |> put_resp_header("idempotency-replayed", "true")
        |> send_resp(status, body)
        |> halt()

      {:in_progress, _fp} ->
        conn
        |> send_json(409, %{error: "request_in_progress", key: key})
        |> halt()

      {:conflict, _stored} ->
        conn
        |> send_json(422, %{error: "idempotency_key_reuse", key: key})
        |> halt()
    end
  end

  # Registers a before_send callback that caches the outgoing response so the
  # next request with the same key can replay it. If the pipeline crashes
  # before a response is sent, the claim is released by the caller's retry path
  # on a subsequent request via TTL expiry.
  defp register_capture(conn, config, key, fingerprint) do
    register_before_send(conn, fn sent_conn ->
      cached = %{
        status: sent_conn.status,
        body: IO.iodata_to_binary(sent_conn.resp_body || ""),
        content_type: response_content_type(sent_conn)
      }

      Store.complete(config.store, key, cached, fingerprint)
      sent_conn
    end)
  end

  defp fingerprint(conn) do
    raw =
      [
        conn.method,
        conn.request_path,
        encode_params(conn.body_params)
      ]
      |> Enum.join("\n")

    :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
  end

  defp encode_params(%Plug.Conn.Unfetched{}), do: ""

  defp encode_params(params) when is_map(params) do
    case Jason.encode(params) do
      {:ok, json} -> json
      {:error, _} -> inspect(params)
    end
  end

  defp encode_params(other), do: inspect(other)

  defp response_content_type(conn) do
    case get_resp_header(conn, "content-type") do
      [value | _] -> value
      [] -> "application/octet-stream"
    end
  end

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
  end
end
