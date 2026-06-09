defmodule Eclipse.BT.StateProviderTest do
  use ExUnit.Case, async: true

  # CMB-06: Eclipse.BT.StateProvider behaviour — domain/0 and build/1 callbacks.
  # Fixture module defined in-test to prove behaviour dispatch (isolated unit test).
  # Tests use mock state only — no live connection.

  alias Eclipse.BT.StateProvider

  defmodule FixtureProvider do
    @moduledoc false
    @behaviour Eclipse.BT.StateProvider

    @impl Eclipse.BT.StateProvider
    def domain, do: :fixture_domain

    @impl Eclipse.BT.StateProvider
    def build(_conn_pid), do: %{hp: 100, max_hp: 150}
  end

  describe "behaviour declares domain/0 and build/1 callbacks" do
    test "module implementing StateProvider is recognized via behaviours/1" do
      assert Eclipse.BT.StateProvider in (FixtureProvider.__info__(:attributes)[:behaviour] || [])
    end

    test "behaviour module exposes domain/0 callback" do
      callbacks = StateProvider.behaviour_info(:callbacks)
      assert {:domain, 0} in callbacks
    end

    test "behaviour module exposes build/1 callback" do
      callbacks = StateProvider.behaviour_info(:callbacks)
      assert {:build, 1} in callbacks
    end
  end

  describe "a module implementing the behaviour returns its domain atom and a state map" do
    test "domain/0 returns the registered domain atom" do
      assert FixtureProvider.domain() == :fixture_domain
    end

    test "build/1 returns a map (mock conn_pid as self())" do
      result = FixtureProvider.build(self())
      assert is_map(result)
    end

    test "build/1 map is accessible by key" do
      result = FixtureProvider.build(self())
      assert result.hp == 100
      assert result.max_hp == 150
    end
  end
end
