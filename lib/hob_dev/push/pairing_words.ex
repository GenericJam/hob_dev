defmodule HobDev.Push.PairingWords do
  @moduledoc """
  The three words a target shows, which a person types on the development machine: `ivory-tunnel-goat`.

  There are 400 words, so 64,000,000 ways to combine three. That is few enough for a computer to try
  them all in a while, so nothing made from the words may ever let anyone check a guess on his own. That is
  what `HobDev.Push.Srp` is for. Each guess then has to be tried on the target, which takes five.

  No two words begin with the same three letters, so a slip of the finger seldom makes another word of the
  list. Words that sound like others, and unpleasant ones, are left out.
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
    acid actor adapt airport alarm anchor angle animal ankle antenna apple april arch arrow artist
    athlete atom autumn avocado axis baby bacon badge ball bamboo banana barrel battle beauty belt
    bench bicycle bike biology bird black blouse blue boat bonus book bottom bounce brain breeze
    brick broom bubble buffalo bulb bundle burger cabin cactus cake calm camp canal captain card
    castle catalog cave celery chair chef chicken chunk cinnamon circle city clay cliff clock
    cluster coach coconut code coffee coil column comic concert copper corn cotton cousin coyote
    crane cream crystal cube cupboard curve cushion cycle dance dawn dentist desert diamond dice
    diet dinner dolphin donkey door drama dress drive drum duck dune eagle early echo ecology edge
    eight elbow element energy engine envelope episode eyebrow fall farm fashion fence festival
    field film finger fire fish flag flight flock fluid foot forest frame friend frost fruit
    furnace gadget galaxy game garage genius giant gift giggle ginger giraffe glass globe goat
    gold goose gown grain green grid grocery guitar half hammer happy hawk heart hedgehog helmet
    hero hill hobby holiday honey horse hotel icon idea inch iron island item ivory jacket jaguar
    jazz jeans jelly jewel join joke journey judge juice jump jungle kangaroo ketchup kingdom kite
    kiwi knee ladder lake lamp laptop laundry lava lawn leaf lemon leopard letter library lift
    limb lion little lobster lock logic loop lounge luggage lunch lyrics machine magnet mango
    maple marble mask math meadow mechanic melody menu milk mirror month moon motor mouse movie
    muffin museum napkin neck nest noodle novel ocean october office olive olympic onion opera
    orange orbit orchard organ ostrich oval oven oxygen oyster paddle page palm panda paper park
    path pelican pencil pepper phone piano picnic pigeon pilot pipe pizza plate plug poem pond
    pool potato powder prize pudding pumpkin pupil purse puzzle pyramid quarter quiz rabbit
    raccoon radio rail raven recipe ribbon rice river robot rocket roof runway salad sand sausage
    school screen season shadow shell ship shoe shrimp shuffle silver skate sketch skirt sleep
    slice smile snap snow soap sock song soup spice spoon spring square stadium stone street
    subway sugar suit summer sunset table tank tape taxi tennis thunder ticket tiger timber tissue
    toast tomato tool topic torch town traffic tree trophy truck tube tunnel turtle twin umbrella
    vacuum valley video village violin visa volcano voyage wagon wall water west wheat window wire
    yard yellow zebra zone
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
  Reads what a person typed: three words in any case, with spaces or hyphens around them.

  `{:unknown_words, words}` names those that aren't in the list, as they were typed, so that a typing
  mistake is found before anything is sent.
  """
  @spec parse(String.t()) ::
          {:ok, String.t()}
          | {:error, {:unknown_words, [String.t(), ...]} | {:not_three_words, non_neg_integer()}}
  def parse(text) do
    typed = text |> String.replace_invalid() |> String.split(~r/[\s\-]+/u, trim: true)
    words = Enum.map(typed, &String.downcase/1)

    case {Enum.reject(typed, &(String.downcase(&1) in @known)), words} do
      {[], [_, _, _]} -> {:ok, Enum.join(words, "-")}
      {[], _other} -> {:error, {:not_three_words, length(words)}}
      {unknown, _words} -> {:error, {:unknown_words, unknown}}
    end
  end
end
