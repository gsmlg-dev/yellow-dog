defmodule YellowDog.ConfigSpec.SvcParams do
  @moduledoc "Pure validation and wire encoding of SVCB presentation parameters."

  @keys ~w(mandatory alpn no-default-alpn port ipv4hint ech ipv6hint dohpath)
  @by_name @keys |> Enum.with_index() |> Map.new()
  @by_number @by_name |> Map.new(fn {name, number} -> {number, name} end)

  @spec parse(String.t()) :: {:ok, String.t(), binary()} | :error
  def parse(text) when is_binary(text) and byte_size(text) <= 8192 do
    with {:ok, tokens} <- tokens(text, []),
         true <- length(tokens) <= 128,
         {:ok, params} <- encode_params(tokens),
         true <- valid_dependencies?(params) do
      ordered = Enum.sort(params)
      canonical = Enum.map_join(ordered, " ", fn {_key, {text, _wire}} -> text end)

      wire =
        for {key, {_text, value}} <- ordered,
            into: <<>>,
            do: <<key::16, byte_size(value)::16, value::binary>>

      {:ok, canonical, wire}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  defp tokens(<<space, rest::binary>>, acc) when space in [32, 9], do: tokens(rest, acc)
  defp tokens("", acc), do: {:ok, Enum.reverse(acc)}

  defp tokens(text, acc) do
    with [_, name, rest] <- Regex.run(~r/\A([a-zA-Z0-9-]+)(.*)\z/s, text),
         {:ok, key} <- key(name),
         {:ok, value, tail} <- token_value(rest) do
      tokens(tail, [{key, value} | acc])
    else
      _ -> :error
    end
  end

  defp token_value(""), do: {:ok, "", ""}
  defp token_value(<<space, _::binary>> = rest) when space in [32, 9], do: {:ok, "", rest}

  defp token_value(<<?=, ?", rest::binary>>) do
    with {:ok, value, tail} <- quoted(rest, ""),
         true <- tail == "" or :binary.first(tail) in [32, 9] do
      {:ok, value, tail}
    else
      _ -> :error
    end
  end

  defp token_value(<<?=, rest::binary>>), do: unquoted(rest, "")
  defp token_value(_), do: :error

  defp quoted(<<?", rest::binary>>, acc), do: {:ok, acc, rest}

  defp quoted(<<?\\, byte, rest::binary>>, acc) when byte in 32..126,
    do: quoted(rest, acc <> <<?\\, byte>>)

  defp quoted(<<byte, rest::binary>>, acc) when byte in 32..126,
    do: quoted(rest, acc <> <<byte>>)

  defp quoted(_, _), do: :error

  defp unquoted("", acc), do: {:ok, acc, ""}

  defp unquoted(<<space, _::binary>> = rest, acc) when space in [32, 9],
    do: {:ok, acc, rest}

  defp unquoted(<<?\\, byte, rest::binary>>, acc) when byte in 32..126,
    do: unquoted(rest, acc <> <<?\\, byte>>)

  defp unquoted(<<byte, rest::binary>>, acc) when byte in 33..126 and byte not in [?", ?\\],
    do: unquoted(rest, acc <> <<byte>>)

  defp unquoted(_, _), do: :error

  defp key(name) do
    name = String.downcase(name)

    case Map.fetch(@by_name, name) do
      {:ok, number} -> {:ok, number}
      :error -> numeric_key(name)
    end
  end

  defp numeric_key("key" <> number) do
    with {number, ""} when number in 0..65_534 <- Integer.parse(number), do: {:ok, number}
  end

  defp numeric_key(_), do: :error
  defp key_name(number), do: Map.get(@by_number, number, "key#{number}")

  defp encode_params(tokens) do
    Enum.reduce_while(tokens, {:ok, %{}}, fn {key, raw}, {:ok, acc} ->
      with false <- Map.has_key?(acc, key),
           {:ok, value, wire} <- encode_value(key, raw) do
        name = key_name(key)
        text = if value == nil, do: name, else: name <> "=" <> value
        {:cont, {:ok, Map.put(acc, key, {text, wire})}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp encode_value(0, raw) do
    with {:ok, names} <- components(raw),
         {:ok, keys} <- map_ok(names, &key/1),
         true <- keys != [] and 0 not in keys and Enum.uniq(keys) == keys do
      keys = Enum.sort(keys)
      {:ok, Enum.map_join(keys, ",", &key_name/1), for(key <- keys, into: <<>>, do: <<key::16>>)}
    else
      _ -> :error
    end
  end

  defp encode_value(1, raw) do
    with {:ok, protocols} <- components(raw),
         true <- protocols != [] and Enum.uniq(protocols) == protocols,
         true <- Enum.all?(protocols, &(byte_size(&1) in 1..255)) do
      text = protocols |> Enum.map_join(",", &escaped(&1, true)) |> then(&("\"" <> &1 <> "\""))
      wire = for protocol <- protocols, into: <<>>, do: <<byte_size(protocol), protocol::binary>>
      {:ok, text, wire}
    else
      _ -> :error
    end
  end

  defp encode_value(2, ""), do: {:ok, nil, <<>>}
  defp encode_value(2, _), do: :error

  defp encode_value(3, raw) do
    with {:ok, value} <- unescape(raw),
         {port, ""} when port in 0..65_535 <- Integer.parse(value) do
      {:ok, Integer.to_string(port), <<port::16>>}
    else
      _ -> :error
    end
  end

  defp encode_value(key, raw) when key in [4, 6] do
    with {:ok, addresses} <- components(raw),
         true <- addresses != [],
         {:ok, parsed} <- map_ok(addresses, &address(&1, key)),
         true <- Enum.uniq(parsed) == parsed do
      text = Enum.map_join(parsed, ",", fn {name, _} -> name end)
      wire = Enum.map(parsed, &elem(&1, 1)) |> IO.iodata_to_binary()
      {:ok, text, wire}
    else
      _ -> :error
    end
  end

  defp encode_value(5, raw) do
    with {:ok, value} <- unescape(raw),
         {:ok, wire} when byte_size(wire) > 0 <- Base.decode64(value) do
      {:ok, "\"" <> Base.encode64(wire) <> "\"", wire}
    else
      _ -> :error
    end
  end

  defp encode_value(key, raw) do
    with {:ok, wire} <- unescape(raw) do
      if key == 7 and not (String.valid?(wire) and String.starts_with?(wire, "/")) do
        :error
      else
        {:ok, "\"" <> escaped(wire, false) <> "\"", wire}
      end
    end
  end

  defp address(text, key) do
    size = if key == 4, do: 4, else: 8

    with {:ok, ip} when tuple_size(ip) == size <-
           :inet.parse_strict_address(:binary.bin_to_list(text)) do
      width = if key == 4, do: 8, else: 16
      wire = for part <- Tuple.to_list(ip), into: <<>>, do: <<part::size(width)>>
      {:ok, {ip |> :inet.ntoa() |> to_string() |> String.downcase(), wire}}
    else
      _ -> :error
    end
  end

  defp valid_dependencies?(params) do
    mandatory =
      case params[0] do
        nil -> []
        {_text, wire} -> for <<key::16 <- wire>>, do: key
      end

    Enum.all?(mandatory, &Map.has_key?(params, &1)) and
      (not Map.has_key?(params, 2) or Map.has_key?(params, 1))
  end

  defp components(raw), do: components(raw, "", [])

  defp components("", current, acc) do
    with {:ok, values} <- map_ok(Enum.reverse([current | acc]), &unescape/1),
         true <- Enum.all?(values, &(&1 != "")) do
      {:ok, values}
    else
      _ -> :error
    end
  end

  defp components(<<?\\, byte, rest::binary>>, current, acc),
    do: components(rest, current <> <<?\\, byte>>, acc)

  defp components(<<?,, rest::binary>>, current, acc), do: components(rest, "", [current | acc])

  defp components(<<byte, rest::binary>>, current, acc),
    do: components(rest, current <> <<byte>>, acc)

  defp unescape(raw), do: unescape(raw, "")
  defp unescape("", acc), do: {:ok, acc}

  defp unescape(<<?\\, a, b, c, rest::binary>>, acc)
       when a in ?0..?9 and b in ?0..?9 and c in ?0..?9 do
    byte = (a - ?0) * 100 + (b - ?0) * 10 + c - ?0
    if byte <= 255, do: unescape(rest, acc <> <<byte>>), else: :error
  end

  defp unescape(<<?\\, byte, rest::binary>>, acc) when byte in 32..126,
    do: unescape(rest, acc <> <<byte>>)

  defp unescape(<<byte, rest::binary>>, acc) when byte in 32..126 and byte != ?\\,
    do: unescape(rest, acc <> <<byte>>)

  defp unescape(_, _), do: :error

  defp escaped(value, comma?) do
    for <<byte <- value>>, into: "" do
      cond do
        byte in [?", ?\\] or (comma? and byte == ?,) -> <<?\\, byte>>
        byte in 32..126 -> <<byte>>
        true -> "\\" <> String.pad_leading(Integer.to_string(byte), 3, "0")
      end
    end
  end

  defp map_ok(values, callback) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case callback.(value) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, result} -> {:ok, Enum.reverse(result)}
      _ -> :error
    end
  end
end
