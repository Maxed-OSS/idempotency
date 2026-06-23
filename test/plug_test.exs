defmodule Idempotency.PlugTest do
  use ExUnit.Case, async: true
  import Plug.Test
  import Plug.Conn

  alias Idempotency.Store

  setup do
    name = :"plug_store_#{System.unique_integer([:positive])}"
    start_supervised!({Store, name: name, sweep_ms: 60_000})
    opts = Idempotency.Plug.init(store: name)
    %{opts: opts}
  end

  defp run_pipeline(conn, opts, handler) do
    conn = Idempotency.Plug.call(conn, opts)

    if conn.halted do
      conn
    else
      handler.(conn)
    end
  end

  defp post(key, body) do
    conn(:post, "/charges", body)
    |> put_req_header("content-type", "application/json")
    |> then(fn c -> if key, do: put_req_header(c, "idempotency-key", key), else: c end)
    |> Plug.Parsers.call(
      Plug.Parsers.init(parsers: [:json], json_decoder: Jason, pass: ["*/*"])
    )
  end

  test "passes through when no key is present", %{opts: opts} do
    counter = :counters.new(1, [])

    handler = fn conn ->
      :counters.add(counter, 1, 1)
      send_resp(conn, 201, "ok")
    end

    conn = run_pipeline(post(nil, "{}"), opts, handler)
    assert conn.status == 201
    assert :counters.get(counter, 1) == 1
  end

  test "runs the handler once and replays the cached response", %{opts: opts} do
    counter = :counters.new(1, [])

    handler = fn conn ->
      :counters.add(counter, 1, 1)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(201, ~s({"id":"ch_1"}))
    end

    first = run_pipeline(post("key-1", ~s({"amount":100})), opts, handler)
    assert first.status == 201
    assert first.resp_body == ~s({"id":"ch_1"})
    refute get_resp_header(first, "idempotency-replayed") == ["true"]

    second = run_pipeline(post("key-1", ~s({"amount":100})), opts, handler)
    assert second.status == 201
    assert second.resp_body == ~s({"id":"ch_1"})
    assert get_resp_header(second, "idempotency-replayed") == ["true"]

    assert :counters.get(counter, 1) == 1
  end

  test "rejects a reused key with a different body", %{opts: opts} do
    handler = fn conn -> send_resp(conn, 201, "ok") end

    first = run_pipeline(post("key-2", ~s({"amount":100})), opts, handler)
    assert first.status == 201

    conflict = run_pipeline(post("key-2", ~s({"amount":999})), opts, handler)
    assert conflict.status == 422
    assert conflict.halted
    assert conflict.resp_body =~ "idempotency_key_reuse"
  end

  test "returns 409 while a request with the same key is in progress", %{opts: opts} do
    # Simulate an outstanding claim by claiming directly against the store.
    store = opts.store
    conn = post("key-3", ~s({"amount":100}))

    fingerprint =
      :crypto.hash(
        :sha256,
        Enum.join(["POST", "/charges", Jason.encode!(conn.body_params)], "\n")
      )
      |> Base.encode16(case: :lower)

    assert {:ok, :claimed} = Store.claim(store, "key-3", fingerprint)

    in_progress = run_pipeline(conn, opts, fn c -> send_resp(c, 201, "ok") end)
    assert in_progress.status == 409
    assert in_progress.halted
    assert in_progress.resp_body =~ "request_in_progress"
  end

  test "ignores non-guarded methods", %{opts: opts} do
    counter = :counters.new(1, [])

    handler = fn conn ->
      :counters.add(counter, 1, 1)
      send_resp(conn, 200, "list")
    end

    conn =
      conn(:get, "/charges")
      |> put_req_header("idempotency-key", "key-4")

    out = run_pipeline(conn, opts, handler)
    assert out.status == 200
    assert :counters.get(counter, 1) == 1
  end
end
