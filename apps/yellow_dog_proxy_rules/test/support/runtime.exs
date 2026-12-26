defmodule YellowDog.ProxyRules.Source.LocalTestWatcher do
  use GenServer

  def start_link(options), do: GenServer.start_link(__MODULE__, options)
  def subscribe(pid), do: GenServer.call(pid, {:subscribe, self()})

  @impl true
  def init(options) do
    test_process = Keyword.get(options, :test_process)
    if test_process, do: send(test_process, {:watcher_started, self(), options})

    {:ok,
     %{
       subscriber: nil,
       test_process: test_process,
       on_subscribe: Keyword.get(options, :on_subscribe)
     }}
  end

  @impl true
  def handle_call({:subscribe, subscriber}, _from, state) do
    if state.on_subscribe, do: state.on_subscribe.()
    if state.test_process, do: send(state.test_process, {:watcher_subscribed, self()})
    {:reply, :ok, %{state | subscriber: subscriber}}
  end

  @impl true
  def handle_info({:event, path, events}, state) do
    if state.subscriber, do: send(state.subscriber, {:file_event, self(), {path, events}})
    {:noreply, state}
  end

  def handle_info({:crash, reason}, state), do: {:stop, reason, state}
  def handle_info(_message, state), do: {:noreply, state}
end

defmodule YellowDog.ProxyRules.TestTransport do
  @behaviour YellowDog.ProxyRules.Transport

  @impl true
  def get(url, headers, options) do
    controller = Keyword.fetch!(options, :transport_controller)
    public_options = Keyword.delete(options, :transport_controller)
    send(controller, {:transport_request, self(), url, headers, Map.new(public_options)})

    receive do
      {:transport_response, :crash} -> exit(:transport_crash)
      {:transport_response, response} -> response
    end
  end
end

defmodule YellowDog.ProxyRules.TestRuntime do
  alias YellowDog.ProxyRules.{Configuration, Source, TestTransport}

  def child_spec(directory) do
    {:ok, config} =
      Configuration.load(%{
        source_url: "https://example.test/gfwlist.txt",
        state_directory: Path.join(directory, "state"),
        local_proxy_list_path: Path.join(directory, "proxy.txt"),
        local_direct_list_path: Path.join(directory, "direct.txt")
      })

    {YellowDog.ProxyRules.Supervisor,
     configuration: config,
     initial_fetch: false,
     file_system: Source.LocalTestWatcher,
     transport: TestTransport,
     transport_options: [transport_controller: self()]}
  end
end
