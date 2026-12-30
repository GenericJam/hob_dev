%{
  configs: [
    %{
      name: "default",
      # A Credo plugin, not a check: under checks.enabled Credo ignores it.
      plugins: [{ExSlop, []}],
      files: %{
        included: ["lib/", "test/"],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      strict: true,
      checks: %{
        enabled:
          [
            {Credo.Check.Readability.Specs, files: %{excluded: ["test/"]}},
            {Credo.Check.Refactor.UnlessWithElse, []},
            {Jump.CredoChecks.AvoidFunctionLevelElse, []},
            {Jump.CredoChecks.AvoidLoggerConfigureInTest, []},
            {Jump.CredoChecks.TestHasNoAssertions, []},
            {Jump.CredoChecks.TooManyAssertions, []},
            {Jump.CredoChecks.TopLevelAliasImportRequire, []},
            {Jump.CredoChecks.WeakAssertion, []},
            {Jump.CredoChecks.VacuousTest, []}
          ] ++ Enum.map(ExSlop.recommended_checks(), &{&1, []}),
        disabled: [
          {Credo.Check.Readability.SinglePipe, []}
        ]
      }
    }
  ]
}
