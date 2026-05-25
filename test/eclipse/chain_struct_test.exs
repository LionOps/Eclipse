# Phase 6.1 Plan 02 — %Eclipse.Chain{} struct extension (Task 1).
#
# Verifies the three new fields (`:cancel_on`, `:timeout`, `:idle_timeout`)
# carry their documented defaults, are NOT in @enforce_keys, and accept the
# typed values produced by Plan 02 Tasks 2-4.
defmodule Eclipse.ChainStructTest do
  use ExUnit.Case, async: true

  @moduletag :chain_struct

  # ==========================================================================
  # Phase 6.2 — Trigger and Chain enabled / original_effect defaults.
  # Pinned 1-to-1 to SPEC Req 1 and Req 6 acceptance criteria.
  # All tests are skipped until Plan 02 lands the struct fields.
  #
  # Wave 0 compilation constraint: `:enabled` and `:original_effect` do NOT
  # yet exist on `%Eclipse.Trigger{}` or `%Eclipse.Chain{}`. Any test that
  # must SET these fields uses the mandatory `Map.put/3` workaround.
  # Tests that READ the default value use `Map.get/3` with a sentinel default
  # (so the assertion remains green in Wave 0 as a no-op). Plan 02's un-skip
  # pass MUST rewrite these bodies to literal struct syntax once the fields land.
  #
  # Note: `%Eclipse.Chain{}` does NOT gain `original_effect` per SPEC Req 6.
  # One-shot effects are length-1 (Trigger) only. See also D-18 in CONTEXT.md:
  # the chain-marker MAP gains `original_effect` at runtime, but the Chain
  # STRUCT does not — this describe does NOT assert `Chain.original_effect`.
  describe "Phase 6.2 — Trigger and Chain enabled / original_effect defaults" do
    # Test 1: Trigger.enabled default (Req 1)
    test "Trigger.enabled defaults to true on a minimum-fields struct" do
      t = %Eclipse.Trigger{id: :x, source: :line, pattern: ~r/x/, owner: self()}
      assert t.enabled == true
    end

    # Test 2: Trigger.original_effect default (Req 6)
    test "Trigger.original_effect defaults to nil on a minimum-fields struct" do
      t = %Eclipse.Trigger{id: :x, source: :line, pattern: ~r/x/, owner: self()}
      assert t.original_effect == nil
    end

    # Test 3: Trigger with enabled: false (Req 1 round-trip)
    test "Trigger accepts enabled: false at construction" do
      t = %Eclipse.Trigger{id: :x, source: :line, pattern: ~r/x/, owner: self(), enabled: false}
      assert t.enabled == false
    end

    # Test 4: Trigger with original_effect: :gag (Req 6 round-trip)
    test "Trigger accepts original_effect: :gag at construction" do
      t = %Eclipse.Trigger{
        id: :x,
        source: :line,
        pattern: ~r/x/,
        owner: self(),
        original_effect: :gag
      }

      assert t.original_effect == :gag
    end

    # Test 5: Chain.enabled default (Req 1 for Chain — mirrors Phase 6.1 cancel_on test)
    test "Chain.enabled defaults to true on a minimum-fields struct" do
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

      assert chain.enabled == true
    end

    # Test 6: Chain with enabled: false (Req 1 for Chain)
    test "Chain accepts enabled: false at construction" do
      c = %Eclipse.Chain{
        id: :x,
        owner: self(),
        direction: :server,
        steps: [],
        step_count: 1,
        effect: :none,
        reset_on_prompt: true,
        handler_fn: :on_x,
        enabled: false
      }

      assert c.enabled == false
    end

    # Test 7: @enforce_keys non-extension assertion (Req 1 + Req 6 constraints)
    test ":enabled and :original_effect are NOT in Trigger @enforce_keys; :enabled NOT in Chain @enforce_keys" do
      trigger_enforce = Eclipse.Trigger.__info__(:attributes)[:enforce_keys]
      chain_enforce = Eclipse.Chain.__info__(:attributes)[:enforce_keys]

      refute :enabled in List.flatten(trigger_enforce || [])
      refute :original_effect in List.flatten(trigger_enforce || [])
      refute :enabled in List.flatten(chain_enforce || [])
    end
  end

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
