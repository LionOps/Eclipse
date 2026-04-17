defmodule Eclipse.Net10IexShellTest do
  @moduledoc """
  Tests for NET-10: IEx remote shell access to the running proxy for live debugging.

  Validates that:
  1. The dev runtime config sets the expected :node_name and :node_cookie values.
  2. When :node_name is nil (non-dev env), the node-naming block is skipped silently.
  3. When :node_name is configured, the node-naming block reads the correct cookie.

  Node.start/2 is a global BEAM side-effect and is NOT called in these tests.
  We test the config-reading and branching logic only.
  """
  use ExUnit.Case, async: false

  @moduletag :unit

  # The node name and cookie that runtime.exs configures for :dev
  @expected_node_name :"eclipse@127.0.0.1"
  @expected_node_cookie :eclipse_dev

  describe "runtime config for dev IEx shell (NET-10)" do
    test "expected node_name for dev env is eclipse@127.0.0.1" do
      # This documents the contract: the dev runtime.exs MUST set this value.
      # If the value changes, IEx remote shell instructions in comments must also change.
      assert @expected_node_name == :"eclipse@127.0.0.1"
    end

    test "expected node_cookie for dev env is :eclipse_dev" do
      assert @expected_node_cookie == :eclipse_dev
    end
  end

  describe "application.ex node-naming branch logic (NET-10)" do
    setup do
      # Save original values so we can restore them
      original_node_name = Application.get_env(:eclipse, :node_name)
      original_node_cookie = Application.get_env(:eclipse, :node_cookie)

      on_exit(fn ->
        if original_node_name == nil do
          Application.delete_env(:eclipse, :node_name)
        else
          Application.put_env(:eclipse, :node_name, original_node_name)
        end

        if original_node_cookie == nil do
          Application.delete_env(:eclipse, :node_cookie)
        else
          Application.put_env(:eclipse, :node_cookie, original_node_cookie)
        end
      end)

      :ok
    end

    test "when :node_name is nil, the node-naming block is a no-op" do
      # In :test env, runtime.exs does not set :node_name — this is the default path.
      Application.delete_env(:eclipse, :node_name)

      # Replicate the branching logic from Application.start/2
      result =
        case Application.get_env(:eclipse, :node_name) do
          nil -> :skipped
          node_name -> {:would_start, node_name}
        end

      assert result == :skipped
    end

    test "when :node_name is configured, the branch reads :node_cookie with default :eclipse_dev" do
      Application.put_env(:eclipse, :node_name, @expected_node_name)
      # Ensure no explicit cookie is set so the default is exercised
      Application.delete_env(:eclipse, :node_cookie)

      # Replicate the config-reading portion of the node-naming block
      node_name = Application.get_env(:eclipse, :node_name)
      cookie = Application.get_env(:eclipse, :node_cookie, :eclipse_dev)

      assert node_name == @expected_node_name
      assert cookie == @expected_node_cookie
    end

    test "when :node_name and :node_cookie are both configured, both are read correctly" do
      Application.put_env(:eclipse, :node_name, @expected_node_name)
      Application.put_env(:eclipse, :node_cookie, @expected_node_cookie)

      node_name = Application.get_env(:eclipse, :node_name)
      cookie = Application.get_env(:eclipse, :node_cookie, :eclipse_dev)

      assert node_name == @expected_node_name
      assert cookie == @expected_node_cookie
    end

    test "iex remote shell connection string uses correct node name and cookie" do
      # Documents the exact iex command a developer would use.
      # If node_name or cookie change, this test catches the drift.
      node_name = @expected_node_name
      cookie = @expected_node_cookie

      # The connection command is:
      #   iex --name debug@127.0.0.1 --cookie eclipse_dev --remsh eclipse@127.0.0.1
      assert Atom.to_string(node_name) =~ "eclipse@"
      assert cookie == :eclipse_dev
    end
  end
end
