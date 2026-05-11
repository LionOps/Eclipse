defmodule Eclipse.Plugins.PingTest do
  @moduledoc """
  Phase 6 Plan 07 Task 1 RED — pin the surface of Eclipse.Plugins.Ping
  (D-12 worked example) before the GREEN authoring of lib/eclipse/plugins/ping.ex.

  Two assertions:
    1. The module exists and `use Eclipse.Plugin, name: :eclipse_ping`-style
       framework hooks are present (`__eclipse_register_chains__/0` is the
       observable proof that at least one `match` decorator was processed by
       the Phase 6 macro layer).
    2. The handler `on_ping/4` is exported with arity 4 — D-09's arity bump
       for non-conditional declarative chains (`(captures, seg, conn_pid, state)`).
  """
  use ExUnit.Case, async: true

  alias Eclipse.Plugins.Ping

  @moduletag :unit

  test "Eclipse.Plugins.Ping module exists and is loadable" do
    assert Code.ensure_loaded?(Ping)
  end

  test "Eclipse.Plugins.Ping has __eclipse_register_chains__/0 (proves a match decorator was registered)" do
    assert function_exported?(Ping, :__eclipse_register_chains__, 0)
  end

  test "Eclipse.Plugins.Ping.on_ping/4 is exported (D-09 arity-4 non-conditional handler)" do
    assert function_exported?(Ping, :on_ping, 4)
  end

  test "Eclipse.Plugins.Ping declares deps: [] (no plugin dependencies)" do
    assert Ping.__eclipse_deps__() == []
  end

  test "on_ping/4 with nil conn_pid is a no-op (defensive scaffolding — IN-02)" do
    # The defensive nil-pid clause in lib/eclipse/plugins/ping.ex:61 exists
    # for "test scaffolding or future direct invocation"; this test pins it
    # so it isn't dead code. State should pass through unchanged and no
    # ConnectionHandler.inject/2 call should be attempted (which would crash
    # on nil pid).
    seg = %Eclipse.Segment{type: :gmcp, source: :client, flags: MapSet.new()}
    assert {:ok, %{}} = Ping.on_ping([], seg, nil, %{})
  end
end
