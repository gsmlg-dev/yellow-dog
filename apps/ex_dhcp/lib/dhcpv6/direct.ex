defmodule DHCPv6.Direct do
  @moduledoc """
  Bounded codec for direct DHCPv6 clients using IA_NA (RFC 9915).

  Validates the whole message before returning any associations. DUIDs are
  opaque, IAIDs are scoped to the client, and client-supplied lifetimes and
  timers never determine server policy. Relay envelopes, IA_TA, and IA_PD are
  outside this profile. The generic `DHCPv6.Message` API remains unchanged.
  """

  alias DHCPv6.{IpUtil, Message}
  alias DHCPv6.Message.Option

  @client_types [1, 3, 4, 5, 6, 8, 9, 11]
  @max_packet 4096
  @max_ias 8
  @max_addresses 4
  @max_total_addresses 16

  @type association :: {non_neg_integer(), [:inet.ip6_address()]}
  @type t :: %__MODULE__{
          msg_type: integer(),
          transaction_id: <<_::24>>,
          client_id: binary() | nil,
          server_id: binary() | nil,
          ias: [association()]
        }
  defstruct [:msg_type, :transaction_id, :client_id, :server_id, ias: []]

  @doc "Decode and validate a direct request addressed to this server."
  @spec decode(binary(), binary()) :: {:ok, t()} | :error
  def decode(<<type, _::binary>> = packet, server_id)
      when type in @client_types and byte_size(packet) <= @max_packet and
             byte_size(server_id) in 3..130 do
    with {:ok, msg} <- Message.from_iodata(packet),
         true <- length(msg.options) <= 64,
         opts = Enum.group_by(msg.options, & &1.option_code, & &1.option_data),
         true <- valid_options?(opts),
         {:ok, client} <- identifier(opts[1]),
         true <- type == 11 or client != nil,
         {:ok, server} <- identifier(opts[2]),
         true <- addressed?(type, server, server_id),
         {:ok, ias} <- associations(Map.get(opts, 3, []), []),
         true <- valid_ias?(type, ias),
         true <- Enum.sum_by(ias, fn {_, ips} -> length(ips) end) <= @max_total_addresses do
      {:ok,
       %__MODULE__{
         msg_type: type,
         transaction_id: msg.transaction_id,
         client_id: client,
         server_id: server,
         ias: ias
       }}
    else
      _ -> :error
    end
  end

  def decode(_, _), do: :error

  defp valid_options?(opts) do
    not Enum.any?([4, 5, 9, 25, 26], &Map.has_key?(opts, &1)) and
      (opts[6] == nil or match?([oro] when rem(byte_size(oro), 2) == 0, opts[6])) and
      (opts[8] == nil or match?([<<_::16>>], opts[8])) and
      opts[14] in [nil, [<<>>]]
  end

  defp identifier(nil), do: {:ok, nil}
  defp identifier([id]) when byte_size(id) in 3..130, do: {:ok, :binary.copy(id)}
  defp identifier(_), do: :error

  defp addressed?(type, id, _) when type in [1, 4, 6], do: is_nil(id)
  defp addressed?(11, nil, _), do: true
  defp addressed?(_, id, server), do: id == server

  defp valid_ias?(11, ias), do: ias == []
  defp valid_ias?(4, ias), do: Enum.any?(ias, fn {_, ips} -> ips != [] end)

  defp valid_ias?(type, ias) when type in [8, 9],
    do: ias != [] and Enum.all?(ias, fn {_, ips} -> ips != [] end)

  defp valid_ias?(_, ias), do: ias != []

  defp associations([], acc), do: {:ok, Enum.reverse(acc)}

  defp associations([<<iaid::32, _timers::64, rest::binary>> | tail], acc)
       when length(acc) < @max_ias do
    with false <- List.keymember?(acc, iaid, 0),
         {:ok, ips} <- addresses(rest, []) do
      associations(tail, [{iaid, ips} | acc])
    else
      _ -> :error
    end
  end

  defp associations(_, _), do: :error

  defp addresses(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp addresses(data, acc) do
    case Option.parse_option(data) do
      {:ok, %Option{option_code: 5, option_data: <<n::128, _lifetimes::64, extra::binary>>}, rest}
      when length(acc) < @max_addresses ->
        ip = IpUtil.int_to_ip6(n)

        if ip not in acc and valid_suboptions?(extra),
          do: addresses(rest, [ip | acc]),
          else: :error

      {:ok, option, rest} ->
        if extension?(option), do: addresses(rest, acc), else: :error

      _ ->
        :error
    end
  end

  defp valid_suboptions?(<<>>), do: true

  defp valid_suboptions?(data) do
    case Option.parse_option(data) do
      {:ok, option, rest} -> extension?(option) and valid_suboptions?(rest)
      _ -> false
    end
  end

  # Unknown extensions are ignored, but misplaced containers and malformed
  # IAADDRs must never silently turn into requests for a fresh address.
  defp extension?(%Option{option_code: 13, option_data: data}), do: byte_size(data) >= 2
  defp extension?(%Option{option_code: code}), do: code not in [1, 2, 3, 4, 5, 9, 25, 26]

  @doc "Encode an Advertise or Reply, echoing the transaction and optional client identifier."
  @spec response(t(), binary(), [Option.t()]) :: binary()
  def response(request, server_id, options) do
    client = if request.client_id, do: [Option.new(1, request.client_id)], else: []

    Message.to_iodata(%Message{
      msg_type: if(request.msg_type == 1, do: 2, else: 7),
      transaction_id: request.transaction_id,
      options: [Option.new(2, server_id) | client] ++ options
    })
  end

  @spec ia_na(non_neg_integer(), non_neg_integer(), non_neg_integer(), [Option.t()]) :: Option.t()
  def ia_na(iaid, t1, t2, options) do
    nested = Enum.map_join(options, &Option.to_iodata/1)
    Option.new(3, <<iaid::32, t1::32, t2::32, nested::binary>>)
  end

  @spec iaaddr(:inet.ip6_address(), non_neg_integer(), non_neg_integer()) :: Option.t()
  def iaaddr(ip, preferred, valid) do
    Option.new(5, <<IpUtil.ip6_to_binary(ip)::binary, preferred::32, valid::32>>)
  end

  @spec status(non_neg_integer(), binary()) :: Option.t()
  def status(code, message \\ ""), do: Option.new(13, <<code::16, message::binary>>)
end
