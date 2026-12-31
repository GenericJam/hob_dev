defmodule HobDev.Push.ExplainTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.{Explain, Protocol}

  @summary %{loaded: ["Elixir.A"], deleted: [], left: []}

  # One of each kind in `t:HobDev.Push.error/0`, by what its first element or itself is.
  @errors %{
    unknown_words: {:unknown_words, ["tunel"]},
    not_three_words: {:not_three_words, 2},
    invalid_words: :invalid_words,
    invalid_label: :invalid_label,
    invalid_address: :invalid_address,
    not_private: {:not_private, {8, 8, 8, 8}},
    unproven: :unproven,
    wrong_key: :wrong_key,
    not_trusted: :not_trusted,
    not_paired: {:not_paired, :wrong_words},
    version_mismatch: {:version_mismatch, ["OTP differs", "Elixir differs"]},
    too_large: {:too_large, 70_000_000, 67_108_864},
    target_changed: :target_changed,
    refused: {:refused, [{"Elixir.A", "it isn't the app's"}]},
    incomplete: {:incomplete, @summary, [{"Elixir.A", "it calls native code"}]},
    no_answer: {:no_answer, :closed},
    connect: {:connect, :econnrefused}
  }

  # The type is the list to go by. It is read from the compiled module.
  test "every error has a sentence" do
    {:ok, types} = Code.Typespec.fetch_types(HobDev.Push)

    {:error, {:type, _line, :union, members}, []} =
      types |> Keyword.values() |> List.keyfind(:error, 0)

    kinds =
      for member <- members do
        case member do
          {:atom, _line, kind} -> kind
          {:type, _line, :tuple, [{:atom, _atom_line, kind} | _more]} -> kind
        end
      end

    assert Enum.sort(kinds) == Enum.sort(Map.keys(@errors))

    for {_kind, error} <- @errors do
      text = Explain.error(error, "windows")
      assert text =~ ~r/\A[A-Z0-9:].*[a-z.)]\.\z/ or text =~ ~r/\Awindows/
      refute text =~ ~r/[{}]|%|Elixir\./
    end
  end

  test "every refusal and every way not to connect says what to do" do
    for refusal <- Protocol.refusals() do
      assert Explain.error({:not_paired, refusal}, "192.168.1.20") =~ "192.168.1.20 says: "
    end

    texts =
      for reason <- [:econnrefused, :closed, :econnreset, :timeout, :ehostunreach, :what_is_this] do
        Explain.error({:connect, reason}, "windows")
      end

    assert Enum.at(texts, 0) =~ "Start `mix hob.host` on it"
    assert Enum.at(texts, 1) == Enum.at(texts, 2)
    assert Enum.at(texts, 4) =~ "host is unreachable"
    for text <- texts, do: refute(text =~ "unknown POSIX")
  end

  # What a target sends is shown in this machine's terminal.
  property "no text of a target can control the terminal" do
    text =
      map(
        list_of(member_of(["\e[2J", "\a", "\n", "\r", "\u202E", "\u2028", "a", "é"])),
        &Enum.join/1
      )

    check all(name <- text, said <- text, reason <- member_of([:refused, :version, :no_answer])) do
      error =
        case reason do
          :refused -> {:refused, [{name, said}]}
          :version -> {:version_mismatch, [said]}
          :no_answer -> {:no_answer, said}
        end

      refute Explain.error(error, "windows") =~ ~r/[\p{C}\p{Zl}\p{Zp}]/u
      refute Explain.module(name) =~ ~r/[\p{C}\p{Zl}\p{Zp}]/u
    end
  end
end
