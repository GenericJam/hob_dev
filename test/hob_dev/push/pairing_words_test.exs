defmodule HobDev.Push.PairingWordsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.PairingWords

  defp three_words, do: list_of(member_of(PairingWords.all()), length: 3)

  # As people type: any case, any spaces, hyphens and dashes, also around the words.
  defp typed(words) do
    gap =
      map(
        list_of(member_of([" ", "-", "–", "—", "\t", "\n", "\u00A0"]), min_length: 1),
        &Enum.join/1
      )

    gen all(
          gaps <- list_of(gap, length: 4),
          upper <- list_of(boolean(), length: 40),
          around? <- boolean()
        ) do
      text = words |> Enum.zip(tl(gaps)) |> Enum.map_join(fn {word, gap} -> word <> gap end)
      text = if around?, do: hd(gaps) <> text, else: String.trim(text, List.last(gaps))

      text
      |> String.graphemes()
      |> Enum.with_index(&if(Enum.at(upper, rem(&2, 40)), do: String.upcase(&1), else: &1))
      |> Enum.join()
    end
  end

  test "there are 400 plain words, and three letters are enough to tell them apart" do
    words = PairingWords.all()
    assert Enum.count(words) == 400
    assert Enum.all?(words, &(&1 =~ ~r/\A[a-z]{4,8}\z/))
    assert words |> Enum.uniq_by(&String.slice(&1, 0, 3)) |> Enum.count() == 400
  end

  # So that one read out or typed with a slip isn't another.
  test "no two words differ in one letter" do
    without_one = fn word ->
      letters = String.graphemes(word)

      for {_letter, at} <- Enum.with_index(letters),
          do: {at, letters |> List.delete_at(at) |> Enum.join()}
    end

    words = PairingWords.all()
    changed = for word <- words, shape <- without_one.(word), do: shape
    assert Enum.uniq(changed) == changed

    dropped = for word <- words, {_at, shorter} <- without_one.(word), do: shorter
    assert MapSet.disjoint?(MapSet.new(dropped), MapSet.new(words))
  end

  property "words are read however they are typed" do
    check all(words <- three_words(), text <- typed(words)) do
      assert PairingWords.parse(text) == {:ok, Enum.join(words, "-")}
    end
  end

  property "a word that isn't in the list is named, as it was typed" do
    known = MapSet.new(PairingWords.all())

    check all(
            words <- three_words(),
            other <- string(:alphanumeric, min_length: 1),
            String.downcase(other) not in known,
            at <- integer(0..3)
          ) do
      text = words |> List.insert_at(at, other) |> Enum.join(" ")
      assert PairingWords.parse(text) == {:error, {:unknown_words, [other]}}
    end
  end

  property "any bytes give three words of the list or an error" do
    check all(bytes <- one_of([binary(), string(:printable)])) do
      assert {:error, _reason} = PairingWords.parse(bytes)
    end
  end

  test "too few and too many words are told apart from wrong ones" do
    assert PairingWords.parse("") == {:error, {:not_three_words, 0}}
    assert PairingWords.parse("ivory tunnel") == {:error, {:not_three_words, 2}}
    assert PairingWords.parse("ivory tunnel goat goat") == {:error, {:not_three_words, 4}}
    assert PairingWords.parse("ivory tunel gaot") == {:error, {:unknown_words, ["tunel", "gaot"]}}
  end

  # With 40,000 draws each of the 400 words is expected 300 times. Ten standard deviations are 173, so a
  # fair draw doesn't fail this, and one that favours or misses words does.
  test "each word is as likely as any other, in each place" do
    drawn = for _nth <- 1..40_000, do: String.split(PairingWords.generate(), "-")
    assert Enum.all?(drawn, &match?([_, _, _], &1))

    counts = drawn |> Enum.concat() |> Enum.frequencies()
    assert map_size(counts) == 400
    assert counts |> Map.values() |> Enum.all?(&(&1 in 127..473))

    for place <- 0..2 do
      assert drawn |> Enum.map(&Enum.at(&1, place)) |> Enum.uniq() |> Enum.count() == 400
    end
  end

  property "what is generated can be typed" do
    check all(_nothing <- constant(nil)) do
      words = PairingWords.generate()
      assert PairingWords.parse(words) == {:ok, words}
    end
  end
end
