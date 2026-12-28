defmodule YellowDog.Worker.FlowAudit.OPNsense.Settings do
  @moduledoc false
  @max_file 8_192

  def read(path) do
    with {:ok, stat} <- File.lstat(path),
         true <- private?(stat),
         {:ok, io} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        # Recheck the open descriptor in case the file was just replaced.
        with {:ok, info} <- :file.read_file_info(io),
             current = File.Stat.from_record(info),
             true <- private?(current) and current.inode == stat.inode,
             {:ok, data} when byte_size(data) == current.size <- :file.read(io, @max_file + 1) do
          Jason.decode(data)
        else
          _ -> :invalid
        end
      after
        :file.close(io)
      end
    else
      {:error, _} -> :unavailable
      _ -> :invalid
    end
  end

  defp private?(%{type: :regular, size: n, mode: mode}) do
    n in 1..@max_file and Bitwise.band(mode, 0o7777) in [0o400, 0o600]
  end

  defp private?(_), do: false

  def credentials(%{"url" => url, "key" => key, "secret" => secret} = config)
      when is_binary(url) and is_binary(key) and is_binary(secret) do
    with true <-
           Regex.match?(~r/\A[\x20-\x7e]{1,1024}\z/, key) and not String.contains?(key, ":"),
         true <- Regex.match?(~r/\A[\x20-\x7e]{1,1024}\z/, secret),
         true <- valid_ca?(config["ca_file"]),
         {:ok, %URI{scheme: "https", host: host, port: port, path: path} = uri} <- URI.new(url),
         true <- is_binary(host) and Regex.match?(~r/\A[A-Za-z0-9.:-]{1,253}\z/, host),
         true <- port in 1..65_535 and path in [nil, "/"],
         true <- is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      {:ok, uri, "Basic " <> Base.encode64(key <> ":" <> secret)}
    end
  end

  def credentials(_), do: :invalid

  defp valid_ca?(nil), do: true

  defp valid_ca?(file) when is_binary(file),
    do: Path.type(file) == :absolute and File.regular?(file)

  defp valid_ca?(_), do: false
end
