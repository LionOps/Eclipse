defmodule Eclipse.BT.ModelTest do
  use ExUnit.Case, async: true

  # CMB-05: Eclipse.BT.Model struct — domain-keyed aggregate of state.
  # Tests use mock state constructed directly — no live connection.

  describe "absent domain key returns nil via Map.get/2" do
    test "Map.get on unpopulated model returns nil" do
      model = %Eclipse.BT.Model{}
      assert Map.get(model, :combat) == nil
    end

    test "Map.get on unpopulated model for any key returns nil" do
      model = %Eclipse.BT.Model{}
      assert Map.get(model, :balance) == nil
      assert Map.get(model, :anything) == nil
    end
  end

  describe "Map.put/3 populates a domain key accessible via model.domain" do
    test "Map.put/3 adds a domain key to the model" do
      model = %Eclipse.BT.Model{}
      model = Map.put(model, :balance, %{eq: 0.0, bal: 0.0})
      assert model.balance == %{eq: 0.0, bal: 0.0}
    end

    test "domain key is directly accessible via dot syntax after Map.put/3" do
      model = %Eclipse.BT.Model{}
      model = Map.put(model, :balance, %{eq: 0.0})
      assert model.balance.eq == 0.0
    end

    test "multiple domains can be populated independently" do
      model = %Eclipse.BT.Model{}
      model = Map.put(model, :balance, %{eq: 1.0})
      model = Map.put(model, :combat, %{affs: [:recklessness]})
      assert model.balance.eq == 1.0
      assert model.combat.affs == [:recklessness]
    end

    test "absent domain still returns nil after other domains are populated" do
      model = %Eclipse.BT.Model{}
      model = Map.put(model, :balance, %{eq: 0.0})
      assert Map.get(model, :combat) == nil
    end
  end
end
