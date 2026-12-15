defmodule YellowDog.ConfigSpec.SvcParamsTest do
  use ExUnit.Case, async: true

  alias YellowDog.ConfigSpec.SvcParams

  test "encodes common keys in ascending order and preserves ALPN preference" do
    assert {:ok, ~s(alpn="h3,h2" port=8443 ipv4hint=192.0.2.10),
            <<1::16, 6::16, 2, "h3", 2, "h2", 3::16, 2::16, 8443::16, 4::16, 4::16, 192, 0, 2,
              10>>} =
             SvcParams.parse(~s(ipv4hint="192.0.2.10" port="08443" alpn="h3,h2"))
  end

  test "normalizes mandatory, IPv6 hints, ECH and opaque parameters" do
    input =
      ~s(key65400="a\\032b" ipv6hint="2001:0DB8::1,2001:db8::2" ech="AQID" mandatory=key65400,ech)

    assert {:ok, canonical, wire} = SvcParams.parse(input)

    assert canonical ==
             ~s(mandatory=ech,key65400 ech="AQID" ipv6hint=2001:db8::1,2001:db8::2 key65400="a b")

    assert <<0::16, 4::16, 5::16, 65400::16, 5::16, 3::16, 1, 2, 3, 6::16, 32::16,
             _ipv6::binary-size(32), 65400::16, 3::16, "a b">> = wire

    assert {:ok, ^canonical, ^wire} = SvcParams.parse(canonical)
  end

  test "empty parameters and boolean parameters are represented exactly" do
    assert {:ok, "", <<>>} = SvcParams.parse(" \t ")

    assert {:ok, ~s(alpn="h2" no-default-alpn), <<1::16, 3::16, 2, "h2", 2::16, 0::16>>} =
             SvcParams.parse(~s(no-default-alpn alpn=h2))

    assert {:ok, ~s(key123="" key124=""), <<123::16, 0::16, 124::16, 0::16>>} =
             SvcParams.parse(~s(key124 key123=""))
  end

  test "DNS escapes round-trip arbitrary opaque octets" do
    assert {:ok, ~S(key123="\000\255\"\\"), <<123::16, 4::16, 0, 255, ?", ?\\>>} =
             SvcParams.parse(~S(key123="\000\255\"\\"))
  end

  test "parameter names are case insensitive and escaped ALPN commas remain within one ID" do
    assert {:ok, ~S(mandatory=alpn alpn="h2\,special,h3"),
            <<0::16, 2::16, 1::16, 1::16, 14::16, 10, "h2,special", 2, "h3">>} =
             SvcParams.parse(~S(MANDATORY=ALPN ALPN="h2\,special,h3"))
  end

  test "arbitrary octets cannot crash address parameter validation" do
    assert :error = SvcParams.parse(~S(ipv4hint="\255"))
    assert :error = SvcParams.parse(~S(ipv6hint="\000"))

    for byte <- 0..255 do
      opaque = "key65400=\"\\" <> String.pad_leading(to_string(byte), 3, "0") <> "\""
      assert {:ok, canonical, <<65400::16, 1::16, ^byte>>} = SvcParams.parse(opaque)
      assert {:ok, ^canonical, <<65400::16, 1::16, ^byte>>} = SvcParams.parse(canonical)
    end
  end

  test "every encoded octet is either rejected or preserved by canonical parameter parsing" do
    for key <- ~w(mandatory alpn no-default-alpn port ipv4hint ech ipv6hint dohpath),
        byte <- 0..255 do
      text = key <> "=\"\\" <> String.pad_leading(to_string(byte), 3, "0") <> "\""

      case SvcParams.parse(text) do
        {:ok, canonical, wire} -> assert {:ok, ^canonical, ^wire} = SvcParams.parse(canonical)
        :error -> :ok
      end
    end
  end

  test "rejects malformed, ambiguous and inconsistent parameters" do
    for text <- [
          ~s(alpn="h2" alpn=h3),
          "key1=h2 alpn=h3",
          "no-default-alpn",
          "no-default-alpn=1 alpn=h2",
          "mandatory=mandatory",
          "mandatory=alpn",
          "mandatory=port,port port=443",
          "alpn=",
          "alpn=h2,,h3",
          "alpn=h2,h2",
          "port=-1",
          "port=65536",
          "ipv4hint=example.com",
          "ipv4hint=2001:db8::1",
          "ipv6hint=192.0.2.1",
          "ech=invalid!",
          "key65535=x",
          "unknown=x",
          ~s(alpn="unterminated),
          ~s(alpn="h2"junk),
          ~S(key123="\999"),
          "key123=x\nport=443",
          String.duplicate("x", 8193)
        ] do
      assert :error = SvcParams.parse(text), text
    end
  end
end
