defmodule HobDev.Push.VersionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Version
  alias HobDev.TestSupport.PushGenerators

  defp base_version do
    %Version{
      protocol: 1,
      otp_release: "29",
      elixir: "1.20.1",
      nif_version: "2.18",
      arch: "x86_64-pc-linux-gnu",
      native_lib: %{version: "0.3.0", variant: "gpui_component-inspect", sources_digest: "abc"}
    }
  end

  test "OTP mismatch returns an error explaining both versions" do
    host = base_version()
    client = %{host | otp_release: "28"}
    result = Version.check(host, client)

    assert result.status == :error
    assert Version.format_mismatches(result.mismatches) =~ "OTP 29"
    assert Version.format_mismatches(result.mismatches) =~ "OTP 28"
  end

  test "Elixir minor mismatch is an error while patch skew is a warning" do
    host = base_version()
    minor = Version.check(host, %{host | elixir: "1.19.5"})
    patch = Version.check(host, %{host | elixir: "1.20.2"})
    pre = Version.check(host, %{host | elixir: "1.20.0-rc.5"})

    assert minor.status == :error
    assert patch.status == :warning
    assert pre.status == :warning
  end

  test "native library mismatch names rebuild requirement" do
    host = base_version()
    client = %{host | native_lib: %{host.native_lib | sources_digest: "def"}}
    result = Version.check(host, client)

    assert result.status == :error
    assert Version.format_mismatches(result.mismatches) =~ "rebuild the native library"
  end

  test "protocol and nif_version mismatches are errors when native libs are present" do
    host = base_version()
    proto = Version.check(host, %{host | protocol: 2})
    nif = Version.check(host, %{host | nif_version: "2.17"})

    assert proto.status == :error
    assert nif.status == :error
  end

  property "matching versions with differing system arch return ok" do
    check all version <- PushGenerators.version(),
              other_arch <-
                StreamData.member_of([
                  "x86_64-pc-linux-gnu",
                  "aarch64-apple-darwin",
                  "x86_64-pc-windows-msvc"
                ]) do
      assert Version.check(version, %{version | arch: other_arch}) == %{status: :ok, mismatches: []}
    end
  end

  property "different otp_release always returns error" do
    check all version <- PushGenerators.version(),
              delta <- StreamData.integer(1..5) do
      other_otp = version.otp_release |> String.to_integer() |> Kernel.+(delta) |> to_string()
      assert %{status: :error} = Version.check(version, %{version | otp_release: other_otp})
    end
  end
end
