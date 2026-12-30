defmodule YellowDog.Worker.LocalReloadTest do
  use ExUnit.Case, async: true
  alias YellowDog.Worker.{LocalReload, ServiceManager}

  test "managed mode and standalone without a private control directory have no listener" do
    assert LocalReload.children(nil, "/run/worker") == []
    assert LocalReload.children("source.toml", nil) == []
  end

  test "the local command accepts only reload and acknowledges commit or rejection" do
    dir = Path.join(System.tmp_dir!(), "yd-#{Base.url_encode64(:crypto.strong_rand_bytes(8))}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    source = Path.join(dir, "source.toml")

    plan = """
    schema_version = 1
    worker_id = "desk"
    revision = 1
    resources = []
    services = []
    """

    File.write!(source, plan)

    manager =
      start_supervised!(
        {ServiceManager, worker_id: "desk", source: source, data_dir: Path.join(dir, "data")}
      )

    assert ServiceManager.status(manager).ready
    start_supervised!({Task, fn -> LocalReload.listen(dir, manager) end})

    path = Path.join(dir, "reload.sock")
    assert "invalid\n" == request(path, "reload /tmp/other\n", 100)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert "ok\n" == request(path, "reload\n", 0)

    File.write!(source, "invalid source")
    assert "rejected\n" == request(path, "reload\n", 0)
    assert ServiceManager.status(manager).desired["revision"] == 1
  end

  defp request(path, line, attempts) do
    case :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :line], 1000) do
      {:ok, socket} ->
        :ok = :gen_tcp.send(socket, line)
        {:ok, response} = :gen_tcp.recv(socket, 0, 3_000)
        :gen_tcp.close(socket)
        response

      {:error, reason} when reason in [:enoent, :econnrefused] and attempts > 0 ->
        Process.sleep(10)
        request(path, line, attempts - 1)
    end
  end
end
