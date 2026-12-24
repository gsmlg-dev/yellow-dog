defmodule YellowDog.Console.Assets.IconFallbackTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias DuskmoonPhoenix.Component.Icon.Original

  test "original DuskMoon icons have intrinsic dimensions without utility CSS" do
    html = render_component(&Original.dm_icon/1, name: "ui:save")
    svg = LazyHTML.from_fragment(html) |> LazyHTML.query("svg")

    assert LazyHTML.attribute(svg, "data-icon") == ["ui:save"]
    assert LazyHTML.attribute(svg, "width") == ["1em"]
    assert LazyHTML.attribute(svg, "height") == ["1em"]
    assert LazyHTML.attribute(svg, "aria-hidden") == ["true"]
  end
end
