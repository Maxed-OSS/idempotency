defmodule Idempotency.StoreTest do
  use ExUnit.Case, async: true

  alias Idempotency.Store

  setup do
    name = :"store_#{System.unique_integer([:positive])}"
    start_supervised!({Store, name: name, sweep_ms: 60_000})
    %{store: name}
  end

  describe "claim/4" do
    test "claims an unseen key", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
    end

    test "reports in_progress for a second claim while running", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
      assert {:in_progress, "fp"} = Store.claim(store, "k1", "fp")
    end

    test "replays a completed result", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
      assert {:ok, :done} = Store.complete(store, "k1", :done, "fp")
      assert {:completed, :done} = Store.claim(store, "k1", "fp")
    end

    test "reports conflict for a reused key with a different fingerprint", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp-a")
      assert {:conflict, "fp-a"} = Store.claim(store, "k1", "fp-b")
    end

    test ":any fingerprint matches anything", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp-a")
      assert {:in_progress, "fp-a"} = Store.claim(store, "k1", :any)
    end
  end

  describe "complete/4" do
    test "fails when the key was never claimed", %{store: store} do
      assert {:error, :not_claimed} = Store.complete(store, "missing", :x, "fp")
    end

    test "fails on a fingerprint mismatch", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp-a")
      assert {:error, :not_claimed} = Store.complete(store, "k1", :x, "fp-b")
    end
  end

  describe "release/2" do
    test "allows a key to be claimed again after release", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
      assert :ok = Store.release(store, "k1")
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
    end

    test "does not erase a completed result", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
      assert {:ok, :done} = Store.complete(store, "k1", :done, "fp")
      assert :ok = Store.release(store, "k1")
      assert {:completed, :done} = Store.claim(store, "k1", "fp")
    end
  end

  describe "fetch/2" do
    test "returns the live entry", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
      assert {:ok, entry} = Store.fetch(store, "k1")
      assert entry.state == :in_progress
      assert entry.fingerprint == "fp"
    end

    test "returns :error for an unknown key", %{store: store} do
      assert :error = Store.fetch(store, "nope")
    end
  end

  describe "ttl" do
    test "an entry expires after its ttl", %{store: store} do
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp", ttl_ms: 20)
      assert {:ok, :done} = Store.complete(store, "k1", :done, "fp")
      Process.sleep(40)
      assert :error = Store.fetch(store, "k1")
      assert {:ok, :claimed} = Store.claim(store, "k1", "fp")
    end
  end

  describe "run/4" do
    test "runs the function once and caches the result", %{store: store} do
      counter = :counters.new(1, [])

      work = fn ->
        :counters.add(counter, 1, 1)
        :result
      end

      assert {:ok, :result} = Store.run(store, "k1", "fp", work)
      assert {:ok, :result} = Store.run(store, "k1", "fp", work)
      assert :counters.get(counter, 1) == 1
    end

    test "returns a conflict for a mismatched fingerprint", %{store: store} do
      assert {:ok, :a} = Store.run(store, "k1", "fp-a", fn -> :a end)
      assert {:error, {:conflict, "fp-a"}} = Store.run(store, "k1", "fp-b", fn -> :b end)
    end

    test "releases the key when the function raises", %{store: store} do
      assert_raise RuntimeError, fn ->
        Store.run(store, "k1", "fp", fn -> raise "boom" end)
      end

      assert {:ok, :recovered} = Store.run(store, "k1", "fp", fn -> :recovered end)
    end
  end
end
