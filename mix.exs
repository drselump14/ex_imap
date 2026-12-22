defmodule ExImap.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_imap,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases(),
      description: "IMAP4rev1/IMAP4rev2 client and server for Elixir, ported from go-imap v2",
      package: [licenses: ["MIT"]]
    ]
  end

  # Tasks of `mix precommit` run in the test environment.
  def cli, do: [preferred_envs: [precommit: :test]]

  def application do
    [extra_applications: [:logger, :ssl, :crypto, :public_key]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps, do: [{:tagged_with, "~> 0.2.0"}]

  defp aliases do
    [precommit: ["compile --warnings-as-errors", "format --check-formatted", "test"]]
  end
end
