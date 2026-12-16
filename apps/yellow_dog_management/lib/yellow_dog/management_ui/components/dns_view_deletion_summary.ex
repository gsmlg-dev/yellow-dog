defmodule YellowDog.ManagementUI.DnsViewDeletionSummary do
  use YellowDog.ManagementUI, :html

  attr :impact, :map, required: true

  def summary(assigns) do
    ~H"""
    <p>Deleting this View also removes the following resources from Management.</p>
    <ul>
      <li :if={@impact["zones"] != []}>
        Authoritative zones ({length(@impact["zones"])}) · {Enum.join(@impact["zones"], ", ")}
      </li>
      <li :if={@impact["forward_zones"] != []}>
        Forwarding zones ({length(@impact["forward_zones"])}) · {Enum.join(
          @impact["forward_zones"],
          ", "
        )}
      </li>
      <li :if={@impact["assignments"] > 0}>Zone assignments · {@impact["assignments"]}</li>
      <li :if={@impact["cloud_bindings"] > 0}>Cloud sync links · {@impact["cloud_bindings"]}</li>
      <li :if={@impact["pending_imports"] > 0}>
        Pending cloud imports · {@impact["pending_imports"]}
      </li>
    </ul>
    <p>
      Cloud provider records and confirmed versions will be kept. Workers keep their current configuration until you publish a new target.
    </p>
    """
  end
end
