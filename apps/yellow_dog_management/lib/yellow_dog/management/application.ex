defmodule YellowDog.Management.Application do
  use Application
  alias YellowDog.Management.{LogStream, MacDatabase, ProxyRules, Repo, Settings}

  @impl true
  def start(_type, _args) do
    YellowDog.Management.IntegrationSettings.validate!()

    children = [
      Repo,
      YellowDog.Management.Limits,
      {Phoenix.PubSub, name: YellowDog.ManagementUI.PubSub},
      LogStream,
      YellowDog.Management.FlowAudit,
      {MacDatabase, path: Settings.mac_database_path()},
      {Styx, Application.fetch_env!(:yellow_dog_management, Styx)},
      {YellowDog.Management.TaskScheduler, []}
    ]

    children =
      children ++
        ProxyRules.children() ++ [{YellowDog.ManagementUI.Endpoint, Settings.endpoint()}]

    children =
      if Application.get_env(:yellow_dog_management, :task_scheduler_enabled, true),
        do: children,
        else:
          Enum.reject(children, fn child ->
            match?({YellowDog.Management.TaskScheduler, _opts}, child)
          end)

    Supervisor.start_link(children, strategy: :one_for_one, name: YellowDog.Management.Supervisor)
  end

  @impl true
  def config_change(changed, _new, removed) do
    YellowDog.ManagementUI.Endpoint.config_change(changed, removed)
    :ok
  end
end
