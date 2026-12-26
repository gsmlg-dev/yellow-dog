defmodule YellowDog.ProxyRules.OperationalTest do
  use ExUnit.Case, async: true

  @application_root Path.expand("../../..", __DIR__)

  test "one benchmark compilation reports positive operational measurements" do
    Code.require_file(Path.join(@application_root, "bench/proxy_rules_benchmark.exs"))

    assert %{
             # Unmodified GFWList fixture retrieved 2026-07-23.
             # https://github.com/gfwlist/gfwlist/blob/master/LICENSE
             fixture_sha256: "22319f2a1dc096ef57af499f384138eae1842db1f85c28d60530b8abed805985",
             compile_mean_ms: compile_mean_ms,
             artifact_bytes: artifact_bytes,
             lookup_ops_per_second: lookup_ops_per_second
           } =
             apply(YellowDog.ProxyRules.Benchmark, :run, [
               [iterations: 1, lookup_iterations: 100_000]
             ])

    assert compile_mean_ms > 0
    assert artifact_bytes > 0
    assert lookup_ops_per_second > 0
  end
end
