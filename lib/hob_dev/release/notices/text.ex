defmodule HobDev.Release.Notices.Text do
  @moduledoc "Lays out the notices: a list of what is in the app, then each text once."

  @typedoc """
  One piece of software. `texts` are its licences and notices, each with a title. `complete?` is
  whether its own licence is among them. `parts` are others' work inside it.
  """
  @type item :: %{
          name: String.t(),
          version: String.t(),
          licence: String.t() | nil,
          complete?: boolean(),
          texts: [{String.t(), String.t()}],
          parts: [part()]
        }

  @type part :: %{
          name: String.t(),
          licence: String.t(),
          texts: [{String.t(), String.t()}]
        }

  @line String.duplicate("=", 80)

  @doc """
  The notices of `app`. `own` are the applications that are the app itself, `groups` the items
  under a heading each. The order in which items are given makes no difference.
  """
  @spec compose(String.t(), [{String.t(), String.t()}], [{String.t(), [item()]}]) :: String.t()
  def compose(app, own, groups) do
    groups =
      for {heading, [_ | _] = items} <- groups,
          do: {heading, Enum.sort_by(items, &{&1.name, &1.version})}

    numbered =
      groups
      |> Enum.flat_map(fn {_heading, items} -> items end)
      |> Enum.flat_map(&[&1 | &1.parts])
      |> Enum.flat_map(& &1.texts)
      |> number()

    IO.iodata_to_binary([
      """
      THIRD-PARTY NOTICES

      #{app} contains the software listed here, which others made. After each name comes
      the licence that its makers declare, and in brackets the numbers of its licence texts and
      notices, which follow the list. Texts that differ only in spaces and line breaks are given
      once.
      """,
      own_code(own),
      for {heading, items} <- groups do
        ["\n", heading, "\n\n", Enum.map(items, &item_lines(&1, numbered))]
      end,
      "\nTEXTS\n",
      for {_key, %{number: number, titles: titles, text: text}} <- in_order(numbered) do
        [
          ["\n", @line, "\n[#{number}] ", titles |> Enum.reverse() |> Enum.join(", ")],
          ["\n", @line, "\n\n", text, "\n"]
        ]
      end
    ])
  end

  defp own_code([]), do: []

  defp own_code(own) do
    names = own |> Enum.sort() |> Enum.map_join(", ", &label/1)
    ["\nThe app's own code isn't covered: ", names, "\n"]
  end

  defp label({name, version}), do: "#{name} #{version}"

  defp item_lines(item, numbered) do
    [
      ["- ", label({item.name, item.version}), ": ", licence(item)],
      [references(item.texts, numbered), "\n"],
      for part <- item.parts do
        ["    contains ", part.name, ": ", part.licence, references(part.texts, numbered), "\n"]
      end
    ]
  end

  defp licence(%{licence: nil, complete?: true}), do: "see"
  defp licence(%{licence: nil}), do: "no licence found"
  defp licence(%{licence: licence, complete?: true}), do: licence
  defp licence(%{licence: licence}), do: licence <> "; no licence file found"

  defp references(texts, numbered) do
    texts
    |> Enum.map(fn {_title, text} -> numbered[key(text)].number end)
    |> Enum.uniq()
    |> Enum.map(&" [#{&1}]")
  end

  # Numbers in the order of first use, with the titles of all that use a text, last first.
  defp number(texts) do
    Enum.reduce(texts, %{}, fn {title, text}, numbered ->
      Map.update(
        numbered,
        key(text),
        %{number: map_size(numbered) + 1, titles: [title], text: text},
        &%{&1 | titles: if(title in &1.titles, do: &1.titles, else: [title | &1.titles])}
      )
    end)
  end

  defp key(text), do: text |> String.split() |> Enum.join(" ")

  defp in_order(numbered), do: Enum.sort_by(numbered, fn {_key, text} -> text.number end)
end
