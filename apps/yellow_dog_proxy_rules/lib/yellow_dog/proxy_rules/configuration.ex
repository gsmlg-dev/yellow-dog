defmodule YellowDog.ProxyRules.Configuration do
  @moduledoc """
  Validates a complete settings map or applies overrides to the built-in defaults.
  The caller owns configuration loading. Neither operation reads application state.
  """

  alias YellowDog.ProxyRules.Transport.HTTPFetch

  @max_remote_body_size 64 * 1024 * 1024
  @max_diagnostic_sample_limit 1_000

  @root "/var/lib/yellow-dog/proxy-rules"
  @settings [
    source_url: "https://raw.githubusercontent.com/gfwlist/gfwlist/master/gfwlist.txt",
    remote_refresh_interval: 86_400_000,
    remote_connect_timeout: 5_000,
    remote_receive_timeout: 30_000,
    remote_max_body_size: 10_000_000,
    retry_min_interval: 5_000,
    retry_max_interval: 300_000,
    retry_jitter: true,
    local_proxy_list_path: @root <> "/local/proxy-list.txt",
    local_direct_list_path: @root <> "/local/direct-list.txt",
    local_watch_debounce: 500,
    local_reconciliation_interval: 60_000,
    state_directory: @root <> "/state",
    cache_control: "public, max-age=3600",
    unsupported_rule_sample_limit: 20
  ]

  @required Keyword.keys(@settings)
  @defaults Map.new(@settings)
  @enforce_keys @required
  defstruct @required

  @type t :: %__MODULE__{
          source_url: String.t(),
          remote_refresh_interval: pos_integer(),
          remote_connect_timeout: pos_integer(),
          remote_receive_timeout: pos_integer(),
          remote_max_body_size: 1..67_108_864,
          retry_min_interval: pos_integer(),
          retry_max_interval: pos_integer(),
          retry_jitter: boolean(),
          local_proxy_list_path: String.t(),
          local_direct_list_path: String.t(),
          local_watch_debounce: pos_integer(),
          local_reconciliation_interval: pos_integer(),
          state_directory: String.t(),
          cache_control: String.t(),
          unsupported_rule_sample_limit: 0..1_000
        }

  @spec max_remote_body_size() :: pos_integer()
  def max_remote_body_size, do: @max_remote_body_size

  @type error :: {:missing_setting, atom()} | {:invalid_setting, atom()}

  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc "Validates an atom-keyed map of overrides with the built-in defaults."
  @spec load(map()) :: {:ok, t()} | {:error, error()}
  def load(overrides \\ %{})
  def load(%__MODULE__{} = config), do: new(config)

  def load(overrides) when is_map(overrides) do
    if Enum.all?(Map.keys(overrides), &(&1 in @required)) do
      new(Map.merge(@defaults, overrides))
    else
      {:error, {:invalid_setting, :unknown_key}}
    end
  end

  def load(_invalid), do: {:error, {:invalid_setting, :configuration}}

  @doc "Extracts and validates every required setting from a complete map."
  @spec new(map()) :: {:ok, t()} | {:error, error()}
  def new(settings) when is_map(settings) do
    case Enum.find(@required, &(not Map.has_key?(settings, &1))) do
      nil -> build(settings)
      key -> {:error, {:missing_setting, key}}
    end
  end

  def new(_invalid), do: {:error, {:invalid_setting, :configuration}}

  defp build(settings) do
    invalid = Enum.find(@required, &(not valid?(&1, Map.fetch!(settings, &1))))

    cond do
      invalid ->
        {:error, {:invalid_setting, invalid}}

      settings.retry_min_interval > settings.retry_max_interval ->
        {:error, {:invalid_setting, :retry_interval_range}}

      settings.local_proxy_list_path == settings.local_direct_list_path ->
        {:error, {:invalid_setting, :local_direct_list_path}}

      true ->
        {:ok, struct!(__MODULE__, Map.take(settings, @required))}
    end
  end

  defp valid?(:source_url, url), do: HTTPFetch.validate_url(url) == :ok
  defp valid?(:retry_jitter, jitter), do: is_boolean(jitter)
  defp valid?(:remote_max_body_size, size), do: size in 1..@max_remote_body_size
  defp valid?(:unsupported_rule_sample_limit, limit), do: limit in 0..@max_diagnostic_sample_limit

  defp valid?(:cache_control, header) do
    is_binary(header) and String.trim(header) != "" and
      Enum.all?(:binary.bin_to_list(header), &(&1 in 32..126))
  end

  defp valid?(key, path)
       when key in [:local_proxy_list_path, :local_direct_list_path, :state_directory] do
    is_binary(path) and String.valid?(path) and String.trim(path) != "" and
      not String.contains?(path, <<0>>)
  end

  # All remaining settings are millisecond timeouts consumed by the runtime or HTTPFetch.
  defp valid?(_timer, value), do: value in 1..4_294_967_295
end
