defmodule Eclipse.EventsTest do
  @moduledoc """
  Tests for `Eclipse.Events.publish/2` + `subscribe/1` async fanout,
  slow-subscriber non-blocking guarantee, crash isolation, and
  `register/:DOWN` cleanup over the shared `Eclipse.PluginRegistry`
  substrate.
  """
  use ExUnit.Case, async: false

  @moduletag :phase_07_wave_0

  # Fixed pool of compile-time test-topic atoms. Each setup picks one at
  # random and registers an on_exit unsubscribe so leftover subscriptions
  # do not cross-pollute. Compile-time atoms cannot leak the global atom
  # table the way String.to_atom/1 on a unique-integer suffix would —
  # mirrors the security invariant documented in Eclipse.Events.@moduledoc
  # ("the API never accepts binaries to prevent the
  # String.to_atom/1-on-untrusted-input class of bugs").
  @test_topics ~w(
    test_topic_a test_topic_b test_topic_c test_topic_d
    test_topic_e test_topic_f test_topic_g test_topic_h
  )a

  setup do
    topic = Enum.random(@test_topics)
    # Defensive: clear any leftover subscription from a prior test that
    # happened to pick the same topic from the pool before its on_exit
    # ran (covers a race in :DOWN-cleanup tests where Registry pruning
    # is async).
    Eclipse.Events.unsubscribe(topic)
    on_exit(fn -> Eclipse.Events.unsubscribe(topic) end)
    {:ok, topic: topic}
  end

  describe "Eclipse.Events.publish/2 + subscribe/1 — async fanout" do
    test "subscribers receive {:eclipse_event, topic, payload} after publish/2", %{topic: topic} do
      assert :ok = Eclipse.Events.subscribe(topic)
      assert :ok = Eclipse.Events.publish(topic, %{foo: 1})
      assert_receive {:eclipse_event, ^topic, %{foo: 1}}, 50
    end

    test "publish/2 returns :ok with zero subscribers", %{topic: topic} do
      assert :ok = Eclipse.Events.publish(topic, %{anything: :goes})
    end
  end

  describe "Eclipse.Events.subscribe/1 — register + :DOWN cleanup" do
    @tag :register
    test "subscribe/1 registers the caller for the topic", %{topic: topic} do
      assert :ok = Eclipse.Events.subscribe(topic)
      assert :ok = Eclipse.Events.publish(topic, :ping)
      assert_receive {:eclipse_event, ^topic, :ping}, 50
    end

    @tag :register
    test "subscribe/1 called twice returns :ok both times", %{topic: topic} do
      assert :ok = Eclipse.Events.subscribe(topic)
      assert :ok = Eclipse.Events.subscribe(topic)

      # Both registrations dispatch — the same pid receives the envelope twice
      # because Registry `keys: :duplicate` allows multiple entries per pid.
      Eclipse.Events.publish(topic, :ping)
      assert_receive {:eclipse_event, ^topic, :ping}, 50
      assert_receive {:eclipse_event, ^topic, :ping}, 50
    end

    @tag :register
    test "subscriber :DOWN removes the registration", %{topic: topic} do
      parent = self()

      sub_pid =
        spawn(fn ->
          Eclipse.Events.subscribe(topic)
          send(parent, :subscribed)

          receive do
            :exit -> :ok
          end
        end)

      assert_receive :subscribed, 100
      assert [{^sub_pid, _}] = Registry.lookup(Eclipse.PluginRegistry, topic)

      ref = Process.monitor(sub_pid)
      send(sub_pid, :exit)
      assert_receive {:DOWN, ^ref, :process, ^sub_pid, _}, 200

      # Registry auto-removes entries on process death. Poll briefly because
      # Registry cleanup runs asynchronously after the :DOWN.
      Enum.reduce_while(1..50, nil, fn _, _ ->
        case Registry.lookup(Eclipse.PluginRegistry, topic) do
          [] -> {:halt, :ok}
          _ -> Process.sleep(5) && {:cont, nil}
        end
      end)

      assert Registry.lookup(Eclipse.PluginRegistry, topic) == []
    end
  end

  describe "slow subscriber does not block publisher" do
    @tag :slow_subscriber
    test "publish/2 returns immediately even when one subscriber sleeps", %{topic: topic} do
      parent = self()

      _slow =
        spawn(fn ->
          Eclipse.Events.subscribe(topic)
          send(parent, :subscribed)

          receive do
            {:eclipse_event, ^topic, _payload} ->
              # Block the subscriber's handle_info equivalent for 200ms.
              Process.sleep(200)
              send(parent, :slow_done)
          end
        end)

      assert_receive :subscribed, 100

      {elapsed_us, :ok} = :timer.tc(fn -> Eclipse.Events.publish(topic, %{}) end)
      elapsed_ms = div(elapsed_us, 1000)

      # Publish is async fire-and-forget — even with a slow subscriber it must
      # return well under 5ms.
      assert elapsed_ms < 5,
             "publish/2 took #{elapsed_ms}ms — expected <5ms with a 200ms-blocking subscriber"

      # Confirm the slow subscriber DID get the message (eventually).
      assert_receive :slow_done, 500
    end
  end

  describe "subscriber crash isolation" do
    @tag :crash_isolation
    test "crash in one subscriber's handle_info does not affect others", %{topic: topic} do
      parent = self()
      Process.flag(:trap_exit, true)

      # Subscriber B raises on receipt. A and C report receipt back to the test.
      spawn_link(fn ->
        Eclipse.Events.subscribe(topic)
        send(parent, {:subscribed, :a})

        receive do
          {:eclipse_event, ^topic, _} -> send(parent, {:got, :a})
        end
      end)

      crasher_pid =
        spawn(fn ->
          Eclipse.Events.subscribe(topic)
          send(parent, {:subscribed, :b})

          receive do
            {:eclipse_event, ^topic, _} -> raise "deliberate crash in subscriber B"
          end
        end)

      spawn_link(fn ->
        Eclipse.Events.subscribe(topic)
        send(parent, {:subscribed, :c})

        receive do
          {:eclipse_event, ^topic, _} -> send(parent, {:got, :c})
        end
      end)

      # Wait for all three to register before publishing.
      assert_receive {:subscribed, :a}, 100
      assert_receive {:subscribed, :b}, 100
      assert_receive {:subscribed, :c}, 100

      crasher_ref = Process.monitor(crasher_pid)

      Eclipse.Events.publish(topic, :ping)

      assert_receive {:got, :a}, 100
      assert_receive {:got, :c}, 100

      # B raised — confirm it died.
      assert_receive {:DOWN, ^crasher_ref, :process, ^crasher_pid, _}, 200
    end
  end
end
