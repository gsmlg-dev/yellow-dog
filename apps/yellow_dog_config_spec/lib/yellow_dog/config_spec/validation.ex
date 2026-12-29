defmodule YellowDog.ConfigSpec.Validation do
  @moduledoc false

  def shape(map, required, optional, path) do
    keys = Map.keys(map)
    missing = required -- keys
    unknown = keys -- (required ++ optional)

    cond do
      missing != [] -> err(path ++ [hd(missing)], :missing_field, "required field is missing")
      unknown != [] -> err(path ++ [hd(unknown)], :unsupported_field, "field is not supported")
      true -> :ok
    end
  end

  def tuple_width(tuple) when tuple_size(tuple) == 4, do: 32
  def tuple_width(tuple) when tuple_size(tuple) == 8, do: 128

  def tuple_to_bits(tuple) do
    group = if tuple_size(tuple) == 4, do: 8, else: 16

    tuple
    |> Tuple.to_list()
    |> Enum.reduce(0, fn part, acc -> Bitwise.bsl(acc, group) + part end)
  end

  def tuple_ntoa(tuple), do: tuple |> :inet.ntoa() |> to_string() |> String.downcase()

  def integer(value, min, max, _path) when is_integer(value) and value >= min and value <= max,
    do: {:ok, value}

  def integer(_, min, max, path),
    do: err(path, :invalid_integer, "integer must be in #{min}..#{max}")

  def bounded_list(value, max, path) when is_list(value) do
    if length(value) <= max,
      do: {:ok, value},
      else: err(path, :too_many, "list exceeds #{max} entries")
  end

  def bounded_list(_, _, path),
    do: err(path, :invalid_type, "required array is missing or invalid")

  def map_indexed(list, fun, path) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
      result = if is_function(fun, 2), do: fun.(item, path ++ [index]), else: fun.(item)

      case result do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, errors} -> {:halt, {:error, prefix_errors(errors, path ++ [index], fun)}}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp prefix_errors(errors, path, fun) do
    if is_function(fun, 1),
      do: Enum.map(errors, &Map.update!(&1, :path, fn p -> path ++ p end)),
      else: errors
  end

  def unique_values(values, path, code \\ :duplicate) do
    if length(values) == length(Enum.uniq(values)),
      do: :ok,
      else: err(path, code, "duplicate entries are not allowed")
  end

  def err(path, code, message), do: {:error, [%{path: path, code: code, message: message}]}
end
