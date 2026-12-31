defmodule HobDev.Push.Explain do
  @moduledoc """
  What went wrong with a target, in sentences for the person at the development machine: what it is, and
  what to do.
  """

  alias HobDev.Push
  alias HobDev.Push.Address
  alias HobDev.Push.Targets

  @again "Open a pairing there again, with `mix hob.host --pair`"

  @doc """
  The sentences for an error of `HobDev.Push`. `target` is how the person calls the target: its name, or its
  address while there is no name.
  """
  @spec error(Push.error(), String.t()) :: String.t()
  def error({:unknown_words, words}, _target) do
    "Not one of the words a target shows: #{Enum.map_join(words, ", ", &clean/1)}. " <>
      "Look at them again. Nothing was sent, and no try was used."
  end

  def error({:not_three_words, count}, _target),
    do:
      "A target shows three words, and here are #{count}. Nothing was sent, and no try was used."

  def error(:invalid_words, _target), do: "The words have to be text. Nothing was sent."

  def error(:invalid_label, _target) do
    "This machine's name can't be sent to a target: it has to have 1 to 64 bytes and no control " <>
      "characters. Nothing was sent."
  end

  def error(:invalid_address, _target),
    do: "That isn't an address with a port from 1 to 65535. Nothing was sent."

  def error({:not_private, ip}, _target) do
    "#{address(ip)} isn't an address of a network at home or at work. Targets are on the same network " <>
      "as this machine, and have an address such as 192.168.1.20. Nothing was sent."
  end

  def error({:connect, reason}, target), do: "#{clean(target)}: " <> connect(reason)

  def error(:wrong_key, target) do
    "What answers at #{clean(target)}'s address isn't #{clean(target)}: it has another key. Nothing was " <>
      "sent to it. Another machine may have the address now. #{@again}, and pair with it."
  end

  def error(:not_trusted, target) do
    "#{clean(target)} hung up: it doesn't trust this machine, or its pairing is over. #{@again}, and pair " <>
      "with it."
  end

  def error({:not_paired, reason}, target),
    do: "Not paired. #{clean(target)} says: " <> refusal(reason)

  def error(:unproven, target) do
    "Not paired: what answers at #{clean(target)} didn't show that it knows the words, so it may not be your " <>
      "target. If this happens again with the right words, stop and use another network."
  end

  def error({:version_mismatch, texts}, target),
    do: "Nothing was sent to #{clean(target)}. " <> sentences(texts)

  def error({:too_large, size, max}, _target) do
    "The change has #{megabytes(size)} MB, and a push can have #{megabytes(max)}. Nothing was sent. Update " <>
      "the project on the target, build it there and start it again."
  end

  def error(:target_changed, target) do
    "Another push reached #{clean(target)} at the same moment, so this one changed nothing. Push again, " <>
      "if this machine's version is the one to have."
  end

  def error({:refused, problems}, target),
    do: "#{clean(target)} changed nothing. " <> named(problems)

  def error({:incomplete, _summary, problems}, _target), do: "Not all of it. " <> named(problems)

  def error({:no_answer, reason}, target) do
    "The connection to #{clean(target)} ended without an answer (#{reason(reason)}), so it isn't known what " <>
      "became of it. Run the command again: a push sends only what is missing. After a pairing, " <>
      "#{clean(target)} may trust this machine already. #{@again} to be sure."
  end

  defp connect(:econnrefused),
    do: "nothing answers there. Start `mix hob.host` on it, with --network or --address."

  defp connect(reason) when reason in [:closed, :econnreset] do
    "it hung up at once. It takes 16 connections, four from one machine, and only from networks of its own " <>
      "kind. Try again in a moment."
  end

  defp connect(reason) do
    "it can't be reached (#{reason(reason)}). Is it on, is `mix hob.host` running there, are both on the same " <>
      "network, and does its firewall let this in? If its address has changed, pair with it again."
  end

  defp refusal(:no_pairing), do: "no pairing is open. #{@again}."
  defp refusal(:time_over), do: "the five minutes for these words are over. #{@again}."
  defp refusal(:other_words), do: "it shows other words now. Type those."

  defp refusal(:wrong_words) do
    "wrong words. Look at them and type them again. If they are right and are refused twice, stop: another " <>
      "machine may be answering in the target's place. Use another network."
  end

  defp refusal(:last_try) do
    "wrong words, for the fifth time, so its pairing is over. #{@again}. If your words were right, another " <>
      "machine may be answering in the target's place, or using up the tries. Use another network."
  end

  defp refusal(:not_saved),
    do: "the words are right, but it couldn't write down this machine's key. It says why itself."

  defp named(problems),
    do: Enum.map_join(problems, " ", fn {name, text} -> sentence("#{module(name)}: #{text}") end)

  @doc "Texts of a target as sentences."
  @spec sentences([String.t()]) :: String.t()
  def sentences(texts), do: Enum.map_join(texts, " ", &sentence/1)

  defp sentence(text), do: String.trim_trailing(clean(text), ".") <> "."

  @doc "A module's name as people write it."
  @spec module(String.t()) :: String.t()
  def module("Elixir." <> name), do: clean(name)
  def module(name), do: ":" <> clean(name)

  @doc """
  Text of another machine without what a terminal would act on. That a target is trusted to run this machine's
  code doesn't mean that it may write into this machine's terminal.
  """
  @spec clean(String.t()) :: String.t()
  def clean(text), do: String.replace(text, ~r/[\p{C}\p{Zl}\p{Zp}]+/u, " ")

  defp reason(text) when is_binary(text), do: clean(text)
  defp reason(:closed), do: "it was closed"
  defp reason(:timeout), do: "no answer in time"
  defp reason(:not_understood), do: "it sent something else than a target would"

  defp reason(reason) when is_atom(reason) do
    case :inet.format_error(reason) do
      ~c"unknown POSIX error" -> Atom.to_string(reason)
      text -> List.to_string(text)
    end
  end

  defp reason({:tls_alert, {_kind, text}}), do: text |> to_string() |> clean()
  defp reason(other), do: inspect(other)

  defp address(ip) do
    if :inet.is_ip_address(ip),
      do: Address.to_text({ip, Targets.default_port()}, Targets.default_port()),
      else: inspect(ip)
  end

  defp megabytes(size), do: :erlang.float_to_binary(size / 1_000_000, decimals: 1)
end
