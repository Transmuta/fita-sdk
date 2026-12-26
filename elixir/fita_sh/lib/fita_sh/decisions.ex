defmodule FitaSh.Decisions do
  @moduledoc """
  The answer of a flag for the user of the process: puts together the rules in memory (`FitaSh.Rules`),
  the calculation (`FitaSh.Flags`) and the cohort (`FitaSh.Cohorts`), and records what was decided, in
  the scope, in the active span and in Analytics.

  After `FitaSh.close/1`, the configuration goes away and the rules stay: the decision goes on with them
  and with the cohort answers that have already arrived, without asking Fita and without sending
  exposures. An app that is shutting down doesn't change behavior halfway.
  """

  alias FitaSh.{Analytics, Bridge, Client, Cohorts, Context, Flags, Guard, Person, Scope}

  @type t :: %{variant: String.t(), value: String.t(), kind: term()}

  @doc "The decision of the flag, or `nil` without its rules."
  @spec decide(String.t()) :: t() | nil
  def decide(name) do
    with %{} = flag <- rule(name) do
      # `nil` with the SDK off
      config = Client.config()
      scope = Scope.get()
      {decision, final?} = decide(config, flag, context(scope))
      Scope.put_flag(name, decision.variant)
      Bridge.call(:on_flag, [name, decision.variant])

      # an answer that is about to change doesn't count: the experiment would keep the user in the wrong variant
      if config && scope && final?,
        do: Analytics.expose(config, name, decision.variant, scope.user.id)

      Map.put(decision, :kind, flag["kind"])
    end
  end

  # the decision, and whether it is the one that stays: not yet, while Fita hasn't said the user's cohorts
  defp decide(config, flag, context) do
    case if(Flags.cites_cohort?(flag),
           do: Cohorts.answer(config, flag["key"], context),
           else: {:known, nil}
         ) do
      {known, nil} -> {Flags.evaluate(flag, context), known == :known}
      {:known, decision} -> {decision, true}
    end
  end

  @doc """
  Every flag decided for the user, without counting exposure. `:browser` keeps only those Fita marks for the browser
  (`client_side`); a Fita that doesn't say which ones gives none.
  """
  @spec all(:all | :browser) :: %{String.t() => Flags.decision()}
  def all(which) do
    flags = for {_name, flag} <- rules(), do: flag

    if which == :browser and flags != [] and not Enum.any?(flags, &is_map_key(&1, "client_side")) do
      Guard.warn(
        "browser_flags",
        "this Fita doesn't say which flags the browser may see: get_browser_flags gives none, so that no flag meant for the server shows in the page."
      )

      %{}
    else
      config = Client.config()
      context = context(Scope.get())

      for flag <- flags, which == :all or flag["client_side"] == true, into: %{} do
        {decision, _final?} = decide(config, flag, context)
        {flag["key"], decision}
      end
    end
  end

  defp rules do
    :ets.tab2list(:fita_sh_rules)
  rescue
    ArgumentError -> []
  end

  # the table belongs to the application: with it stopped, there are no rules at all
  defp rule(name) do
    :ets.lookup_element(:fita_sh_rules, name, 2, nil)
  rescue
    ArgumentError -> nil
  end

  defp context(scope), do: Person.context(scope && scope.user, Context.device())
end
