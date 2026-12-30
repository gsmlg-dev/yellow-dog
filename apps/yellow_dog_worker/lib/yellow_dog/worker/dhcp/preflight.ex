defmodule YellowDog.Worker.Dhcp.Preflight do
  @moduledoc """
  Offline release entry point. Run with `eval` and two private input files.
  Never start the Worker, read its store or query the incumbent server.
  """
  alias YellowDog.ConfigSpec.DhcpPreflight

  def main do
    {status, report} = run(System.argv(), System.system_time(:second))
    IO.puts(Jason.encode!(report))
    if status != 0, do: System.halt(status)
  end

  @doc false
  def run([plan, inventory], now) do
    with {:ok, toml} <- read(plan, 1_048_576, :unreadable_plan),
         {:ok, json} <- read(inventory, DhcpPreflight.max_bytes(), :unreadable_inventory),
         {:ok, report} <- DhcpPreflight.check(toml, json, now) do
      {if(report.verdict == :clear, do: 0, else: 1), report}
    else
      {:error, error} -> {2, Map.put(error, :verdict, :unknown)}
    end
  end

  def run(_, _), do: {2, %{verdict: :unknown, reason: :expected_plan_and_inventory}}

  defp read(path, limit, reason) do
    with {:ok, %{type: :regular, size: n}} when n in 1..limit//1 <- File.lstat(path),
         {:ok, bytes} when byte_size(bytes) == n <-
           File.open(path, [:binary, :read], &IO.binread(&1, limit + 1)) do
      {:ok, bytes}
    else
      _ -> {:error, %{reason: reason}}
    end
  end
end
