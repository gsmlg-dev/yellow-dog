defmodule YellowDog.Worker.LocalReload do
  @moduledoc """
  Optional, local-only systemd reload control for a standalone Worker.
  Accepts exactly one command, never a path, plan or Erlang expression.
  """

  alias YellowDog.Worker.ServiceManager

  def children(source, directory) when is_binary(source) and is_binary(directory) do
    [
      Supervisor.child_spec({Task, fn -> listen(directory, ServiceManager) end},
        id: __MODULE__,
        restart: :permanent
      )
    ]
  end

  def children(_, _), do: []

  @doc false
  def listen(directory, manager) do
    # The private RuntimeDirectory is the access boundary. Only remove the
    # previous socket after a crash, never overwrite a file or symlink.
    {:ok, %{type: :directory, mode: mode}} = File.lstat(directory)
    true = Bitwise.band(mode, 0o077) == 0
    path = Path.join(directory, "reload.sock")

    case File.lstat(path) do
      {:ok, %{type: :other}} -> :ok = File.rm(path)
      {:error, :enoent} -> :ok
    end

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ifaddr: {:local, path},
        active: false,
        packet: :line,
        packet_size: 32,
        backlog: 2,
        send_timeout: 1_000
      ])

    :ok = File.chmod(path, 0o600)
    accept(listener, manager)
  end

  defp accept(listener, manager) do
    {:ok, socket} = :gen_tcp.accept(listener)

    try do
      :gen_tcp.send(socket, handle(:gen_tcp.recv(socket, 0, 1_000), manager))
    after
      :gen_tcp.close(socket)
    end

    accept(listener, manager)
  end

  defp handle({:ok, "reload\n"}, manager) do
    case ServiceManager.reload(manager) do
      {:ok, result} when result in [:committed, :unchanged] -> "ok\n"
      _ -> "rejected\n"
    end
  catch
    :exit, _ -> "unavailable\n"
  end

  defp handle(_, _), do: "invalid\n"
end
