defmodule HobDev.Push.PairingWords do
  @moduledoc """
  The three words a target shows, which a person types on the development machine: `ivory-tunnel-goat`.

  There are 400 words, so 64,000,000 ways to combine three. That is few enough for a computer to try
  them all in a while, so nothing made from the words may ever let anyone check a guess on his own. That is
  what `HobDev.Push.Srp` is for. Each guess then has to be tried on the target, which takes five.

  No two words begin with the same three letters, so a slip of the finger seldom makes another word of the
  list. No two differ in only one letter, or in only one sound as Americans say them, as far as CMU's
  pronouncing dictionary knows. Unpleasant words are left out.
  """

  # Chosen from the 2048 English words of BIP-39 (https://github.com/bitcoin/bips, bip-0039), which come
  # from https://github.com/trezor/python-mnemonic under the MIT License:
  #
  # Copyright (c) 2013-2016 Pavol Rusnak
  #
  # Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
  # associated documentation files (the "Software"), to deal in the Software without restriction,
  # including without limitation the rights to use, copy, modify, merge, publish, distribute,
  # sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is
  # furnished to do so, subject to the following conditions:
  #
  # The above copyright notice and this permission notice shall be included in all copies or substantial
  # portions of the Software.
  #
  # THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT
  # NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
  # NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES
  # OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
  # CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
  @words ~w(
    acid actor adapt airport alarm album alien anchor angle animal antenna apple april arch
    armor arrow artist athlete atom avocado axis baby bacon badge ball bamboo banana barrel
    basket beauty belt bench bicycle biology bird black blouse blue bonus book border bottom
    bounce brain breeze brick broom brush bubble buffalo bulb bundle burger butter cabin cactus
    cake camp canal captain card castle catalog celery cereal chair chef chicken chunk cinnamon
    circle city clay cliff clock cluster coach coconut coffee coil column comic concert copper
    corn cotton cousin coyote cradle cream cricket cruise crystal cube cupboard curve cushion
    dance decade dentist desert diamond dice diet digital dinner doctor dolphin donkey door
    drama dress drive drum duck dune eagle early ecology edge eight elbow element energy engine
    envelope episode eyebrow family farm fashion father fence festival field film finger fire
    fish flag flight flower fluid foot forest fossil frame friend frost fruit furnace gadget
    galaxy game garage genius giant gift giggle giraffe glass globe goat gold goose gorilla gown
    grape green grid grocery guitar half hammer happy harbor hawk heart hedgehog helmet hero
    hill hobby holiday honey horse hospital hotel icon idea inch insect island ivory jacket
    jaguar jazz jeans jelly jewel join joke journey judge jump jungle kangaroo ketchup kidney
    kingdom kitchen kiwi knee ladder language laptop laundry lava lawn leaf lemon leopard letter
    library limb lion liquid little lizard lobster logic loop lounge luggage lunch lyrics
    machine magnet mango maple marble mask math meadow mechanic medal melody menu milk mirror
    month morning mosquito motor mouse movie muffin museum napkin nature neck nest noodle novel
    number object ocean october office olive olympic onion opera orange orbit orchard organ
    ostrich outdoor oval oven oxygen oyster paddle page palm panda paper park peanut pelican
    pencil phone piano picnic pigeon pilot pioneer pipe pizza plate plug poem pond potato powder
    prize pudding pumpkin pupil purse puzzle pyramid quarter quiz rabbit raccoon radio rail
    raven recipe ribbon river rocket roof runway salad sand sausage school scorpion screen
    season shadow ship shoe shrimp shuffle silver sister skate sketch sleep slice smile snap
    snow sock song spider spoon spring square stadium stone street student subway sugar suit
    summer sunset symbol table tank tape taxi tennis thunder ticket tiger timber tissue toast
    tomato topic torch traffic tree trophy truck tunnel turtle twin umbrella vacuum valley video
    village violin visa volcano voyage wagon walnut water wheat window yellow zebra
  )

  @by_number @words |> Enum.with_index() |> Map.new(fn {word, number} -> {number, word} end)
  @count map_size(@by_number)
  @known MapSet.new(@words)

  @doc "Every word there is, in alphabetical order."
  @spec all() :: [String.t(), ...]
  def all, do: @words

  @doc "Three random words, each as likely as any other, as `parse/1` returns them."
  @spec generate() :: String.t()
  def generate do
    Enum.map_join(1..3, "-", fn _nth -> @by_number[:crypto.strong_rand_range(@count)] end)
  end

  @doc """
  Reads what a person typed: three words in any case, with spaces, hyphens or dashes around them.

  `{:unknown_words, words}` names those that aren't in the list, as they were typed, so that a typing
  mistake is found before anything is sent.
  """
  @spec parse(term()) ::
          {:ok, String.t()}
          | {:error,
             :invalid_words
             | {:unknown_words, [String.t(), ...]}
             | {:not_three_words, non_neg_integer()}}
  def parse(text) when is_binary(text) do
    typed = text |> String.replace_invalid() |> String.split(~r/[\s\-–—]+/u, trim: true)
    words = Enum.map(typed, &String.downcase/1)

    case {Enum.reject(typed, &(String.downcase(&1) in @known)), words} do
      {[], [_, _, _]} -> {:ok, Enum.join(words, "-")}
      {[], _other} -> {:error, {:not_three_words, length(words)}}
      {unknown, _words} -> {:error, {:unknown_words, unknown}}
    end
  end

  # An exception would print them.
  def parse(_not_text), do: {:error, :invalid_words}
end
