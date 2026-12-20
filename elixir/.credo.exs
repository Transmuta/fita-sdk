# The analyzer of the four projects, with Credo's default rules in strict mode. It runs from
# `integrations/` (`mix lint`). Whatever differs from the default has the reason next to it.
%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{
        included: ["fita_sh/", "fita_sh_tracing/", "integrations/", "e2e/", "scripts/"],
        excluded: [~r"/_build/", ~r"/deps/", ~r"/tmp/"]
      },
      checks: %{
        disabled: [
          # the SDK reads the app's Logger metadata; there is no console of ours for it to show up in
          {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig, []}
        ],
        extra: [
          # a function that runs inside Guard.run or Spans.finish already starts one level in
          {Credo.Check.Refactor.Nesting, max_nesting: 3}
        ]
      }
    }
  ]
}
