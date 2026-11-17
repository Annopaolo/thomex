defmodule Thomex.MixProject do
  use Mix.Project

  def project do
    [
      app: :thomex,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      # Test data loaded by thomex_test.exs, not a test file itself.
      test_ignore_filters: [~r/generated_cases\.exs$/],
      description: "Linear-time regular expressions (Thompson NFA / lazy DFA) in pure Elixir",
      deps: []
    ]
  end

  def application do
    [extra_applications: []]
  end
end
