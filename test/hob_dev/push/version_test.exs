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

    assert {:ok, [patch]} = Version.check(@version, %{@version | elixir: "1.20.2"})
    assert patch =~ "this machine 1.20.2"
    assert {:ok, [_note]} = Version.check(@version, %{@version | elixir: "1.20.0-rc.5"})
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

  test "problems are reported together, without the notes" do
    client = %Version{otp: "28", elixir: "1.20.0", native: %{@native | sources: "def"}}
    assert {:error, [otp, native]} = Version.check(@version, client)
    assert otp =~ "OTP"
    assert native =~ "sources"
  end

  property "the same versions give neither a problem nor a note" do
    check all(version <- PushGenerators.version()) do
      assert Version.check(version, version) == {:ok, []}
    end
  end

  # The other side's versions are text from the network.
  property "any difference is reported, whatever the texts are" do
    check all(
            host <- PushGenerators.version(),
            client <- PushGenerators.version(),
            host != client
          ) do
      assert {_result, [_text | _more]} = Version.check(host, client)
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
