# Phase 6.1 Plan 02 — %Eclipse.Chain{} struct extension (Task 1).
#
# Verifies the three new fields (`:cancel_on`, `:timeout`, `:idle_timeout`)
# carry their documented defaults, are NOT in @enforce_keys, and accept the
# typed values produced by Plan 02 Tasks 2-4.
defmodule Eclipse.ChainStructTest do
  use ExUnit.Case, async: true

  @moduletag :chain_struct

  describe "Phase 6.1 — %Eclipse.Chain{} new fields" do
    test "fresh struct (only enforce_keys provided) defaults cancel_on to [], timeout to nil, idle_timeout to nil" do
      chain = %Eclipse.Chain{
        id: :x,
        owner: self(),
        direction: :server,
        steps: [],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_x
      }

      assert chain.cancel_on == []
      assert chain.timeout == nil
      assert chain.idle_timeout == nil
    end

    test "struct accepts populated values for cancel_on, timeout, idle_timeout" do
      # Reuse the same regex value on both sides so Regex equality holds —
      # ~r/.../ literals at different syntactic sites compile to different
      # internal PCRE references and are not == even when their source/opts
      # match.
      pattern = ~r/^stop$/

      chain = %Eclipse.Chain{
        id: :x,
        owner: self(),
        direction: :server,
        steps: [],
        step_count: 2,
        effect: :none,
        reset_on_prompt: false,
        handler_fn: :on_x,
        cancel_on: [%{source: :line, pattern: pattern, modifiers: %{}}],
        timeout: 30_000,
        idle_timeout: 10_000
      }

      assert chain.cancel_on == [%{source: :line, pattern: pattern, modifiers: %{}}]
      assert chain.timeout == 30_000
      assert chain.idle_timeout == 10_000
    end

    test "cancel_on / timeout / idle_timeout are NOT in @enforce_keys (struct/2 with only old keys works)" do
      # `struct/2` raises ArgumentError if @enforce_keys are missing. The three
      # new fields must NOT be in @enforce_keys so existing imperative callers
      # don't break.
      kw = [
        id: :x,
        owner: self(),
        direction: :server,
        steps: [],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_x
      ]

      assert %Eclipse.Chain{} = struct!(Eclipse.Chain, kw)
    end

    test "the three new fields are present in the typespec metadata (via __struct__/0)" do
      keys = Eclipse.Chain.__struct__() |> Map.keys()
      assert :cancel_on in keys
      assert :timeout in keys
      assert :idle_timeout in keys
    end
  end
end
