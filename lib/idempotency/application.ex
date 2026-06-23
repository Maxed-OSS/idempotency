defmodule Idempotency.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Idempotency.Store, name: Idempotency.Store}
    ]

    opts = [strategy: :one_for_one, name: Idempotency.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
