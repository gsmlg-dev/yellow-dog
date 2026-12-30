defmodule YellowDog.Worker.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    children =
      if Application.get_env(:yellow_dog_worker, :boot, true) do
        path = Application.get_env(:yellow_dog_worker, :bootstrap)

        case YellowDog.Worker.Bootstrap.load(path) do
          {:ok, options} ->
            services = [
              {YellowDog.Worker.ServiceManager,
               options
               |> Keyword.delete(:connection)
               |> Keyword.put(:connection_bootstrap, if(options[:connection], do: path))
               |> Keyword.put(:name, YellowDog.Worker.ServiceManager)}
            ]

            case options[:connection] do
              nil ->
                services ++
                  YellowDog.Worker.LocalReload.children(
                    options[:source],
                    System.get_env("YELLOW_DOG_WORKER_RELOAD_DIR")
                  )

              _connection ->
                services ++
                  [
                    {YellowDog.Worker.Connection,
                     [
                       bootstrap_path: path,
                       manager: YellowDog.Worker.ServiceManager
                     ]}
                  ]
            end

          {:error, reason} ->
            raise "Worker bootstrap failed: #{inspect(reason)}"
        end
      else
        []
      end

    Supervisor.start_link([YellowDog.Worker.EventLog | children],
      strategy: :one_for_one,
      name: YellowDog.Worker.Supervisor
    )
  end
end
