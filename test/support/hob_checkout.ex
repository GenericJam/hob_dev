defmodule Hob.TestSupport.HobCheckout do
  @moduledoc """
  The checkout of the hob repository that the `:e2e` tests start real apps from.

  They need `hob_native`'s library and hob's example apps, which the `hob` dependency doesn't
  bring. `HOB_CHECKOUT` names the checkout; AGENTS.md says how to prepare one.
  """

  @form "apps/hob/examples/getting_started/04_controlled_form.exs"

  @doc "The checkout's root; raises when there is none, so that a run without it can't pass."
  @spec root!() :: Path.t()
  def root! do
    root = System.get_env("HOB_CHECKOUT", "")

    if root == "" or not File.regular?(Path.join(root, @form)) do
      raise "HOB_CHECKOUT=#{inspect(root)} is not a checkout of the hob repository; " <>
              "see \"End-to-end tests\" in AGENTS.md"
    end

    Path.expand(root)
  end

  @doc "The command that starts hob's controlled-form example in `root!/0`."
  @spec form_command() :: String.t()
  def form_command, do: "mix run --no-halt #{@form}"

  @doc "The command that starts this repository's app with a planted bug in `root!/0`."
  @spec monkey_command() :: String.t()
  def monkey_command, do: ~s(mix run "#{Path.expand("monkey_app.exs", __DIR__)}")

  @doc """
  The environment those commands need: hob builds its library with every component in
  `MIX_ENV=e2e`, while this VM's `MIX_ENV` is `test`.
  """
  @spec env() :: %{String.t() => String.t()}
  def env, do: %{"MIX_ENV" => "e2e", "RUST_FONTCONFIG_DLOPEN" => "1"}

  @doc "`env/0` as the tasks' `--env` options."
  @spec env_args() :: [String.t()]
  def env_args, do: Enum.flat_map(env(), fn {name, value} -> ["--env", "#{name}=#{value}"] end)
end
