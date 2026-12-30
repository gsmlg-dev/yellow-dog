defmodule DHCPv6.DirectTest do
  use ExUnit.Case, async: true

  alias DHCPv6.{Direct, Message}
  alias DHCPv6.Message.Option

  @server <<4::16, 99::128>>
  @client <<3::16, 1::16, 2, 3, 4, 5, 6, 7>>
  @ip {0xFD00, 0, 0, 0, 0, 0, 0, 1}
  @cid Option.new(1, @client)
  @sid Option.new(2, @server)
  @ia Direct.ia_na(42, 0, 0, [])

  test "decodes IA_NA and encodes the complete IAADDR wire format" do
    # This fixture is independent of Message.Option and the response encoder.
    packet =
      <<1, 7, 8, 9, 1::16, 10::16, @client::binary, 3::16, 40::16, 42::32, 0::64, 5::16, 24::16,
        0xFD00::16, 1::112, 0::64>>

    assert {:ok, %Direct{client_id: @client, ias: [{42, [@ip]}]} = request} =
             Direct.decode(packet, @server)

    ia = Direct.ia_na(42, 1800, 2880, [Direct.iaaddr(@ip, 3600, 7200)])
    reply = Direct.response(request, @server, [ia])

    assert reply ==
             <<2, 7, 8, 9, 2::16, 18::16, @server::binary, 1::16, 10::16, @client::binary, 3::16,
               40::16, 42::32, 1800::32, 2880::32, 5::16, 24::16, 0xFD00::16, 1::112, 3600::32,
               7200::32>>
  end

  test "enforces the message-specific client and server ID rules" do
    for type <- [1, 4, 6, 3, 5, 8, 9] do
      ia = Direct.ia_na(42, 0, 0, [Direct.iaaddr(@ip, 0, 0)])
      server = if type in [1, 4, 6], do: [], else: [@sid]
      wrong = if server == [], do: [@sid], else: []

      assert {:ok, _} = decode(type, [@cid, ia] ++ server)
      assert :error = decode(type, [ia] ++ server)
      assert :error = decode(type, [@cid, ia] ++ wrong)
      assert :error = decode(type, [@cid, ia, Option.new(2, <<3::16, 1>>)])
      assert :error = decode(type, [@cid, @cid, ia] ++ server)
      assert :error = decode(type, [@cid, ia, @sid, @sid])
    end

    for size <- [0, 1, 2, 131] do
      assert :error = decode(1, [Option.new(1, :binary.copy(<<1>>, size)), @ia])
    end

    for size <- [3, 130] do
      duid = :binary.copy(<<1>>, size)
      assert {:ok, %Direct{client_id: ^duid}} = decode(1, [Option.new(1, duid), @ia])
    end
  end

  test "Information-request is type 11 and cannot contain an IA" do
    assert {:ok, request} = decode(11, [Option.new(6, <<23::16>>)])

    assert {:ok, %Message{msg_type: 7, options: [@sid]}} =
             Message.from_iodata(Direct.response(request, @server, []))

    assert {:ok, _} = decode(11, [@cid, @sid])
    assert :error = decode(11, [@cid, @ia])
    assert :error = decode(11, [Option.new(2, @client)])
    for type <- [0, 2, 7, 10, 12, 13, 255], do: assert(:error = decode(type, [@cid, @ia]))
  end

  test "rejects malformed or unsupported options before processing any IA" do
    for bad <- [
          @ia,
          Option.new(3, <<0::88>>),
          Option.new(3, <<0::96, 5::16, 24::16, 0::16>>),
          Option.new(4, <<0::32>>),
          Option.new(5, <<0::192>>),
          Option.new(6, <<1>>),
          Option.new(8, <<1>>),
          Option.new(9, <<>>),
          Option.new(14, <<1>>),
          Option.new(25, <<0::96>>),
          Direct.ia_na(0, 0, 0, [@ia]),
          Direct.ia_na(0, 0, 0, [Option.new(5, <<0::128>>)]),
          Direct.ia_na(0, 0, 0, [Option.new(5, <<0::192, 0>>)]),
          Direct.ia_na(0, 0, 0, [Option.new(5, <<0::192, 5::16, 0::16>>)])
        ] do
      assert :error = decode(1, [@cid, @ia, bad])
    end

    assert :error = decode(4, [@cid, @ia])
    assert :error = decode(8, [@cid, @sid, @ia])
    assert :error = decode(1, [@cid | for(i <- 1..9, do: Direct.ia_na(i, 0, 0, []))])
    extension = Option.new(65_000, <<1>>)
    assert {:ok, _} = decode(1, [@cid, extension, Direct.ia_na(7, 0, 0, [extension])])
  end

  test "all truncations of the minimal stateful request fail closed" do
    packet = encode(1, [@cid, @ia])

    for size <- 0..(byte_size(packet) - 1) do
      assert :error = Direct.decode(binary_part(packet, 0, size), @server)
    end

    assert :error = Direct.decode(packet <> :binary.copy(<<0>>, 4096), @server)
    assert :error = Direct.decode(nil, @server)
  end

  defp decode(type, options), do: Direct.decode(encode(type, options), @server)

  defp encode(type, options) do
    Message.to_iodata(%Message{msg_type: type, transaction_id: <<1, 2, 3>>, options: options})
  end
end
