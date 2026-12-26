defmodule YellowDog.Management.ProxyRules do
  @moduledoc "Management owns the optional proxy rule pipeline and its deployment settings."

  alias YellowDog.Management.IntegrationSettings
  alias YellowDog.ManagementUI.ProxyRulesTelemetryBridge
  alias YellowDog.ProxyRules.Configuration

  @prefix "YELLOW_DOG_MANAGEMENT_PROXY_RULES_"
  @runtime_keys [:initial_fetch, :transport, :transport_options, :file_system]

  def children do
    if enabled?() do
      public_url!()
      runtime = Map.take(overrides(), @runtime_keys) |> Map.to_list()
      options = Keyword.put(runtime, :configuration, configuration!())
      [{YellowDog.ProxyRules.Supervisor, options}, ProxyRulesTelemetryBridge]
    else
      []
    end
  end

  def enabled?, do: setting(:enabled, false)

  def cache_control, do: setting(:cache_control, Configuration.defaults().cache_control)

  def public_url do
    setting(:public_url, IntegrationSettings.get().resource)
  end

  defp public_url! do
    url = public_url()
    uri = URI.parse(url)

    unless uri.port in 1..65_535 and
             Regex.match?(
               ~r/\Ahttps?:\/\/(?:[a-zA-Z0-9.-]+|\[[a-fA-F0-9:]+\])(?::[0-9]+)?\z/,
               url
             ) do
      raise ArgumentError, @prefix <> "PUBLIC_URL must be an HTTP(S) origin"
    end
  end

  def configuration! do
    settings =
      Map.new(Configuration.defaults(), fn {key, default} -> {key, setting(key, default)} end)

    case Configuration.new(settings) do
      {:ok, config} -> config
      {:error, reason} -> raise ArgumentError, "invalid proxy rules settings: #{inspect(reason)}"
    end
  end

  defp overrides, do: Application.get_env(:yellow_dog_management, :proxy_rules, %{})

  defp setting(key, default) do
    Map.get_lazy(overrides(), key, fn ->
      name = @prefix <> String.upcase(Atom.to_string(key))

      case System.get_env(name) do
        nil -> default
        value when is_boolean(default) -> boolean!(name, value)
        value when is_integer(default) -> integer!(name, value)
        value -> value
      end
    end)
  end

  defp boolean!(_name, value) when value in ["true", "1"], do: true
  defp boolean!(_name, value) when value in ["false", "0"], do: false
  defp boolean!(name, _value), do: raise(ArgumentError, "#{name} must be true, false, 1 or 0")

  defp integer!(name, value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> raise ArgumentError, "#{name} must be an integer"
    end
  end
end
