defmodule YellowDog.ProxyRules.Supervisor do
  @moduledoc """
  Starts the proxy-rules pipeline under an explicit owner.

  Pass a configuration struct or an overrides map in `:configuration`.
  With `initial_fetch: false`, only local caches are restored until an explicit
  refresh. The first refresh starts the normal refresh and retry schedule.
  """

  use Supervisor

  alias YellowDog.ProxyRules.{Configuration, Coordinator, Store}
  alias YellowDog.ProxyRules.Source.{Local, Remote}

  def start_link(options), do: Supervisor.start_link(__MODULE__, options, name: __MODULE__)

  @impl true
  def init(options) do
    config = load_configuration!(options)

    initial_fetch = Keyword.get(options, :initial_fetch, true)

    unless is_boolean(initial_fetch) do
      raise ArgumentError, "initial_fetch must be a boolean"
    end

    children = [
      {Task.Supervisor, name: YellowDog.ProxyRules.TaskSupervisor},
      {Store, state_directory: config.state_directory},
      {Remote,
       name: Remote,
       config: config,
       notify: Coordinator,
       task_supervisor: YellowDog.ProxyRules.TaskSupervisor,
       initial_fetch: initial_fetch,
       transport: Keyword.get(options, :transport, YellowDog.ProxyRules.Transport.HTTPFetch),
       transport_options: Keyword.get(options, :transport_options, [])},
      {Local,
       name: Local,
       config: config,
       notify: Coordinator,
       file_system: Keyword.get(options, :file_system, FileSystem)},
      {Coordinator,
       name: Coordinator,
       configuration: config,
       store: {Store, Store},
       remote: {Remote, Remote},
       local: {Local, Local},
       task_supervisor: YellowDog.ProxyRules.TaskSupervisor}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp load_configuration!(options) do
    case Configuration.load(Keyword.get(options, :configuration, %{})) do
      {:ok, config} ->
        config

      {:error, reason} ->
        raise ArgumentError, "invalid proxy-rules configuration: #{inspect(reason)}"
    end
  end
end
