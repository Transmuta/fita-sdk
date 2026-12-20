defmodule FitaSh.Decisions do
  @moduledoc """
  The answer of a flag for the user of the process: puts together the rules in memory (`FitaSh.Rules`),
  the calculation (`FitaSh.Flags`) and the cohort (`FitaSh.Cohorts`), and records what was decided, in
  the scope, in the active span and in Analytics.

  After `FitaSh.close/1`, the configuration goes away and the rules stay: the decision goes on with them
  and with the cohort answers that have already arrived, without asking Fita and without sending
  exposures. An app that is shutting down doesn't change behavior halfway.
  """

  alias FitaSh.{Analytics, Bridge, Client, Cohorts, Fields, Flags, Scope}

  @type t :: %{variant: String.t(), value: String.t(), kind: term()}

  @doc "The decision of the flag, or `nil` without its rules."
  @spec decide(String.t()) :: t() | nil
  def decide(name) do
    with %{} = flag <- rule(name) do
      # `nil` with the SDK off
      config = Client.config()
      scope = Scope.get()
      context = context(scope)

      decision =
        (Flags.cites_cohort?(flag) && Cohorts.answer(config, flag["key"], context)) ||
          Flags.evaluate(flag, context)

      Scope.put_flag(name, decision.variant)
      Bridge.call(:on_flag, [name, decision.variant])
      if config && scope, do: Analytics.expose(config, name, decision.variant, scope.user.id)
      Map.put(decision, :kind, flag["kind"])
    end
  end

  # the table belongs to the application: with it stopped, there are no rules at all
  defp rule(name) do
    :ets.lookup_element(:fita_sh_rules, name, 2, nil)
  rescue
    ArgumentError -> nil
  end

  # who the user is, for the rules: the names are the api's
  defp context(nil), do: %{}

  defp context(%{user: user}) do
    %{"id" => user.id}
    |> Fields.put_if("email", user[:email])
    |> Fields.put_if("company", user[:company])
  end
end
