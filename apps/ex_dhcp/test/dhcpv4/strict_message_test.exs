defmodule DHCPv4.StrictMessageTest do
  use ExUnit.Case, async: true

  alias DHCPv4.Message

  @header <<1, 1, 6, 0, 123::32, 0::32, 0::128, 2, 3, 4, 5, 6, 7, 0::80, 0::512, 0::1024>>
  @cookie <<99, 130, 83, 99>>
  @message_type <<53, 1, 1>>

  test "PAD is a single octet and client IDs remain opaque on both paths" do
    options = <<0, @message_type::binary, 0, 0, 61, 4, 255, 0, 1, 0, 255, 0, 0>>
    packet = @header <> @cookie <> options
    assert {:ok, message} = Message.decode(packet)
    assert message == Message.from_iodata(packet)
    assert [%{type: 53, value: <<1>>}, %{type: 61, value: <<255, 0, 1, 0>>}] = message.options
    assert {:ok, ^message} = message |> DHCP.Parameter.to_iodata() |> Message.decode()
  end

  test "every truncated prefix of a complete message returns an error" do
    packet = @header <> @cookie <> @message_type <> <<50, 4, 10, 0, 0, 42, 255>>
    assert {:ok, _} = Message.decode(packet)

    for length <- 0..(byte_size(packet) - 1) do
      assert {:error, _} = Message.decode(binary_part(packet, 0, length))
    end
  end

  test "invalid or ambiguous options never reach the strict caller" do
    for invalid <- [
          <<50>>,
          <<50, 3, 1, 2, 3>>,
          <<54, 5, 1, 2, 3, 4, 5>>,
          <<52, 1, 1>>,
          <<57, 2, 575::16>>,
          <<61, 0>>,
          <<61, 1, 42>>,
          <<61, 2, 0, 1, 61, 2, 0, 2>>,
          <<54, 4, 1::32, 54, 4, 2::32>>,
          @message_type
        ] do
      assert {:error, _} =
               Message.decode(@header <> @cookie <> @message_type <> invalid <> <<255>>)
    end

    assert {:error, _} = Message.decode(@header <> @cookie <> <<255>>)
    assert {:error, _} = Message.decode(@header <> <<0::32>> <> @message_type <> <<255>>)
    assert {:error, _} = Message.decode(@header <> @cookie <> @message_type <> <<255, 0::4096*8>>)
  end

  test "unknown option fragments stay in wire order without overriding control fields" do
    packet = @header <> @cookie <> @message_type <> <<224, 2, 0, 1, 0, 224, 1, 2, 255>>
    assert {:ok, message} = Message.decode(packet)
    assert [_, %{type: 224, value: <<0, 1>>}, %{type: 224, value: <<2>>}] = message.options

    assert @header <> @cookie <> @message_type <> <<224, 2, 0, 1, 224, 1, 2, 255>> ==
             DHCP.Parameter.to_iodata(message)
  end

  test "legacy API keeps accepting omitted END" do
    assert %{xid: 123} = Message.from_iodata(@header <> @cookie <> @message_type)
  end
end
