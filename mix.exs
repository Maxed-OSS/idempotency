defmodule Idempotency.MixProject do
  use Mix.Project

  def project do
    [
      app: :idempotency,
      version: "0.1.0",
      elixir: "~> 1.16",
      start_permanent: Mix.env() == :prod,
      description: description(),
      package: package(),
      deps: deps(),
      name: "Idempotency",
      source_url: "https://github.com/maxed-oss/idempotency"
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Idempotency.Application, []}
    ]
  end

  defp deps do
    [
      {:plug, "~> 1.15"},
      {:jason, "~> 1.4"},
      {:ex_doc, "~> 0.31", only: :dev, runtime: false}
    ]
  end

  defp description do
    "An idempotency-key store and Plug for safe retries of financial mutations: " <>
      "at-most-once apply, keyed result caching, and TTL expiry."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/maxed-oss/idempotency"},
      files: ~w(lib mix.exs README.md LICENSE)
    ]
  end
end
