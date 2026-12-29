defmodule YellowDog.Worker.DhcpLeaseBindingTest do
  use ExUnit.Case, async: false
  alias YellowDog.Worker.ServiceManager

  @fixture Path.expand("../examples/dhcp-loopback.toml", __DIR__)

  @tag :tmp_dir
  test "live pages only wait for the requested controller and fail fast if it stalls", %{
    tmp_dir: dir
  } do
    {:ok, plan} = YellowDog.ConfigSpec.decode(File.read!(@fixture))
    {port, client_port} = YellowDog.Worker.Test.FakeDnsServer.available_ports({127, 0, 0, 1})

    plan =
      plan
      |> put_in(["services", Access.at(0), "config", "port"], port)
      |> put_in(["services", Access.at(0), "config", "client_port"], client_port)
      |> put_in(["services", Access.at(1), "desired_state"], "stopped")

    manager =
      start_supervised!(
        {ServiceManager, worker_id: plan["worker_id"], source: nil, data_dir: dir}
      )

    assert {:ok, :committed} = ServiceManager.submit_plan(manager, plan)
    %{store: store, controllers: %{"lan4" => v4, "lan6" => v6}} = :sys.get_state(manager)

    # Neither full-plan recovery nor a status call on the other family should
    # sit on the read path, even during the second check after building a page.
    suspended([store, v6], fn ->
      assert {:ok, %{"service_id" => "lan4", "leases" => []}} = read_page(manager)
    end)

    suspended([v4], fn ->
      assert {:error, :unavailable} = read_page(manager)
    end)
  end

  defp read_page(manager) do
    Task.async(fn -> YellowDog.Worker.dhcp_leases("dhcpv4", %{}, manager) end)
    |> Task.await(1_500)
  end

  defp suspended(pids, fun) do
    Enum.each(pids, &:sys.suspend/1)
    fun.()
  after
    Enum.each(pids, &:sys.resume/1)
  end
end
