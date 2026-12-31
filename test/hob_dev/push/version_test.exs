defmodule HobDev.Push.VersionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Version
  alias HobDev.TestSupport.PushGenerators

  @native %{version: "0.3.0", variant: "inspect", sources: "abc"}
  @version %Version{otp: "29", elixir: "1.20.1", native: @native}

  test "another OTP release is a problem that names both and what to do" do
    assert {:error, [text]} = Version.check(@version, %{@version | otp: "28"})
    assert text =~ "the target runs 29, this machine 28"
    assert text =~ "Install the same OTP release"
  end

  test "another minor version of Elixir is a problem, another patch or pre-release a note" do
    assert {:error, [text]} = Version.check(@version, %{@version | elixir: "1.19.5"})
    assert text =~ "the target runs 1.20.1, this machine 1.19.5"

    assert {:ok, [patch], []} = Version.check(@version, %{@version | elixir: "1.20.2"})
    assert patch =~ "this machine 1.20.2"
    assert {:ok, [_note], []} = Version.check(@version, %{@version | elixir: "1.20.0-rc.5"})
  end

  test "each difference in the native library is a problem that says to build it again" do
    for key <- [:version, :variant, :sources] do
      client = %{@version | native: %{@native | key => "other"}}
      assert {:error, [text]} = Version.check(@version, client)
      assert text =~ "native library's #{key} differs"
      assert text =~ "build it again on the target"
    end
  end

  test "a native library on one side only is a problem" do
    none = %{@version | native: nil}
    assert {:error, [text]} = Version.check(none, @version)
    assert text =~ "the target has none"
    assert {:error, [text]} = Version.check(@version, none)
    assert text =~ "this machine named none"
  end

  test "another app is a problem that names both" do
    host = %{@version | app: "notes"}
    assert {:error, [text]} = Version.check(host, %{@version | app: "calc"})
    assert text =~ "The target runs notes, and this project is calc"
    assert {:error, [_text]} = Version.check(host, @version)
    assert {:error, [_text]} = Version.check(@version, host)
  end

  test "a dependency that is another one there is missing, and doesn't stop the push" do
    host = %{@version | deps: %{"jason" => <<1::256>>}}
    client = %{@version | deps: %{"jason" => <<2::256>>}}

    for project <- [<<0::256>>, <<1::256>>] do
      assert {:ok, [], [text]} = Version.check(host, %{client | project: project})
      assert text =~ "jason is another one there"
      assert text =~ "mix deps.get"
    end
  end

  test "a dependency the target doesn't have is a note if mix.exs is the same" do
    client = %{@version | deps: %{"new" => <<1::256>>}}
    assert {:ok, [note], []} = Version.check(@version, client)
    assert note =~ "has no dependency new, though mix.exs is the same"
    assert note =~ "another system, environment or variable"
  end

  test "a dependency the target doesn't have is missing if mix.exs differs" do
    client = %{@version | deps: %{"new" => <<1::256>>}, project: <<1::256>>}
    assert {:ok, [], [text]} = Version.check(@version, client)
    assert text =~ "has no dependency new"
    assert text =~ "the target needs a build of its own"
  end

  test "a dependency that only the target has is a note, whatever mix.exs is" do
    host = %{@version | deps: %{"old" => <<1::256>>}}

    for project <- [<<0::256>>, <<1::256>>] do
      assert {:ok, [note], []} = Version.check(host, %{@version | project: project})
      assert note =~ "Only the target has the dependency old"
    end
  end

  property "every dependency that isn't the same on both is named once, and no other" do
    check all(
            host <- PushGenerators.deps(),
            client <- PushGenerators.deps(),
            project <- map(integer(0..1), &<<&1::256>>)
          ) do
      {:ok, notes, missing} =
        Version.check(%{@version | deps: host}, %{@version | deps: client, project: project})

      names = Enum.uniq(Map.keys(host) ++ Map.keys(client))
      differ = for name <- names, host[name] != client[name], do: name

      told =
        for text <- notes ++ missing,
            [_all, name] = Regex.run(~r/dependency (\w+)/, text),
            do: name

      assert Enum.sort(told) == Enum.sort(differ)
    end
  end

  test "problems are reported together, without the notes" do
    client = %Version{otp: "28", elixir: "1.20.0", native: %{@native | sources: "def"}}
    assert {:error, [otp, native]} = Version.check(@version, client)
    assert otp =~ "OTP"
    assert native =~ "sources"
  end

  property "the same versions give neither a problem nor a note" do
    check all(version <- PushGenerators.version()) do
      assert Version.check(version, version) == {:ok, [], []}
    end
  end

  # The other side's versions are text from the network.
  property "any difference is reported, whatever the texts are" do
    check all(
            host <- PushGenerators.version(),
            client <- PushGenerators.version(),
            host != client
          ) do
      texts =
        case Version.check(host, client) do
          {:ok, notes, []} -> notes
          {:error, problems} -> problems
        end

      assert texts != []
    end
  end

  property "another OTP release is never accepted" do
    check all(
            version <- PushGenerators.version(),
            otp <- PushGenerators.text(),
            otp != version.otp
          ) do
      assert {:error, _problems} = Version.check(version, %{version | otp: otp})
    end
  end
end
