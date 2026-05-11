# Phase 6 Plan 02 un-skips these describes — %Eclipse.MatchContext{} now
# exists in lib/eclipse/match_context.ex (frames + merged + multimatch fields
#
# Phase 6 Task 2 amendment — `merged` restructured from flat
# `%{capture_key => value}` to step-keyed `%{step_name => %{capture_key => value}}`.
# Frame gains `:step` field carrying the step-name atom. step_name is sourced
# from `frame.step` rather than a separate add_frame/4 arg — keeps the API
# uniform across MatchContext callers (the dispatcher writes step_name onto
# the Frame at construction time).
defmodule Eclipse.MatchContextTest do
  use ExUnit.Case, async: true

  @moduletag :match_context

  alias Eclipse.MatchContext
  alias Eclipse.MatchContext.Frame

  describe "default empty context" do
    test "%Eclipse.MatchContext{} default has frames: [], merged: %{}, multimatch: []" do
      ctx = %MatchContext{}
      assert ctx.frames == []
      assert ctx.merged == %{}
      assert ctx.multimatch == []
    end

    test "explicit empty construction matches default" do
      ctx = %MatchContext{frames: [], merged: %{}, multimatch: []}
      assert ctx == %MatchContext{}
    end
  end

  describe "Frame :step field" do
    test "Frame carries a :step atom for step-name identification" do
      f = %Frame{step_index: 1, step: :match, captures: %{}, raw_text: "x"}
      assert f.step == :match
    end

    test "frame propagates :step through add_frame into the merged step-key" do
      ctx =
        MatchContext.add_frame(
          %MatchContext{},
          %Frame{step_index: 1, step: :match, captures: %{room: "kitchen"}, raw_text: "k"}
        )

      assert ctx.merged == %{match: %{room: "kitchen"}}
      assert hd(ctx.frames).step == :match
    end
  end

  describe "add_frame/3 with non-multimatch keys (last-wins INSIDE step submap)" do
    test "three frames under three different step names yield three submaps" do
      ctx0 = %MatchContext{}

      ctx1 =
        MatchContext.add_frame(
          ctx0,
          %Frame{step_index: 1, step: :match, captures: %{room: "kitchen"}, raw_text: "k"}
        )

      ctx2 =
        MatchContext.add_frame(
          ctx1,
          %Frame{step_index: 2, step: :then_1, captures: %{room: "hall"}, raw_text: "h"}
        )

      ctx3 =
        MatchContext.add_frame(
          ctx2,
          %Frame{step_index: 3, step: :then_2, captures: %{room: "porch"}, raw_text: "p"}
        )

      assert ctx3.merged == %{
               match: %{room: "kitchen"},
               then_1: %{room: "hall"},
               then_2: %{room: "porch"}
             }

      assert length(ctx3.frames) == 3
    end

    test "two frames sharing a step name (e.g. repeating step) — last-wins for non-multimatch keys" do
      ctx0 = %MatchContext{}

      ctx =
        ctx0
        |> MatchContext.add_frame(%Frame{
          step_index: 2,
          step: :then_1,
          captures: %{room: "kitchen"},
          raw_text: "k"
        })
        |> MatchContext.add_frame(%Frame{
          step_index: 2,
          step: :then_1,
          captures: %{room: "hall"},
          raw_text: "h"
        })

      # Same step name across both frames — non-multimatch key overwrites
      # within the step's submap.
      assert ctx.merged == %{then_1: %{room: "hall"}}
    end

    test "frames list grows in declaration order (no reverse)" do
      ctx0 = %MatchContext{}
      f1 = %Frame{step_index: 1, step: :match, captures: %{}, raw_text: "first"}
      f2 = %Frame{step_index: 2, step: :then_1, captures: %{}, raw_text: "second"}
      f3 = %Frame{step_index: 3, step: :then_2, captures: %{}, raw_text: "third"}

      ctx =
        ctx0
        |> MatchContext.add_frame(f1)
        |> MatchContext.add_frame(f2)
        |> MatchContext.add_frame(f3)

      assert ctx.frames == [f1, f2, f3]
      assert Enum.map(ctx.frames, & &1.raw_text) == ["first", "second", "third"]
    end
  end

  describe "add_frame/3 with multimatch keys (list-append INSIDE step submap)" do
    test "multimatch keys accumulate inside the step's submap, not at the top level" do
      ctx0 = %MatchContext{}

      ctx =
        ctx0
        |> MatchContext.add_frame(
          %Frame{step_index: 2, step: :then_1, captures: %{item: "a"}, raw_text: nil},
          [:item]
        )
        |> MatchContext.add_frame(
          %Frame{step_index: 2, step: :then_1, captures: %{item: "b"}, raw_text: nil},
          [:item]
        )
        |> MatchContext.add_frame(
          %Frame{step_index: 2, step: :then_1, captures: %{item: "c"}, raw_text: nil},
          [:item]
        )

      assert ctx.merged.then_1.item == ["a", "b", "c"]
    end

    test "mixed multimatch + non-multimatch keys: multimatch accumulates, others overwrite — INSIDE the step submap" do
      ctx0 = %MatchContext{}

      ctx =
        ctx0
        |> MatchContext.add_frame(
          %Frame{
            step_index: 2,
            step: :then_1,
            captures: %{item: "a", room: "kitchen"},
            raw_text: nil
          },
          [:item]
        )
        |> MatchContext.add_frame(
          %Frame{
            step_index: 2,
            step: :then_1,
            captures: %{item: "b", room: "hall"},
            raw_text: nil
          },
          [:item]
        )

      assert ctx.merged.then_1.item == ["a", "b"]
      assert ctx.merged.then_1.room == "hall"
    end

    test "ctx.multimatch tracks the union of multimatch_keys passed across add_frame calls (no duplicates)" do
      ctx0 = %MatchContext{}

      ctx =
        ctx0
        |> MatchContext.add_frame(
          %Frame{step_index: 1, step: :match, captures: %{item: "a"}, raw_text: nil},
          [:item]
        )
        |> MatchContext.add_frame(
          %Frame{step_index: 2, step: :then_1, captures: %{item: "b", weight: 5}, raw_text: nil},
          [:item, :weight]
        )
        |> MatchContext.add_frame(
          %Frame{step_index: 3, step: :then_2, captures: %{weight: 7}, raw_text: nil},
          [:weight]
        )

      # Union, declaration order, no duplicates
      assert ctx.multimatch == [:item, :weight]
    end

    test "single add_frame call with multimatch_keys: [:item] produces merged.<step>.item == [\"a\"] (list)" do
      ctx =
        MatchContext.add_frame(
          %MatchContext{},
          %Frame{
            step_index: 1,
            step: :match,
            captures: %{item: "a", room: "kitchen"},
            raw_text: nil
          },
          [:item]
        )

      assert ctx.merged.match.item == ["a"]
      # Non-multimatch key still overwrites (last-wins) — first value is "kitchen"
      assert ctx.merged.match.room == "kitchen"
    end
  end

  describe "presence-based pattern matching" do
    test "%MatchContext{merged: %{collapse: _}} matches when the named step contributed a frame" do
      ctx =
        %MatchContext{}
        |> MatchContext.add_frame(%Frame{
          step_index: 1,
          step: :match,
          captures: %{},
          raw_text: "begin"
        })
        |> MatchContext.add_frame(%Frame{
          step_index: 2,
          step: :collapse,
          captures: %{},
          raw_text: "down"
        })

      assert match?(%MatchContext{merged: %{collapse: _}}, ctx)
    end

    test "%MatchContext{merged: m} when not is_map_key(m, :collapse) — when the step never matched, no submap entry" do
      ctx =
        %MatchContext{}
        |> MatchContext.add_frame(%Frame{
          step_index: 1,
          step: :match,
          captures: %{},
          raw_text: "begin"
        })

      refute match?(%MatchContext{merged: %{collapse: _}}, ctx)

      assert match?(
               %MatchContext{merged: m} when not is_map_key(m, :collapse),
               ctx
             )
    end

    test "step that contributed no named captures still appears as a submap (empty named-map captures)" do
      # Behavior: a frame with `captures: %{}` (empty NAMED-captures map) DOES
      # write a submap entry — the step matched, just had no named groups.
      ctx =
        MatchContext.add_frame(
          %MatchContext{},
          %Frame{step_index: 1, step: :match, captures: %{}, raw_text: "x"}
        )

      assert match?(%MatchContext{merged: %{match: _}}, ctx)
      assert ctx.merged.match == %{}
    end

    test "step with positional-list captures (no named groups) does NOT enter merged" do
      # Positional captures live on the frame's :captures field but produce
      # no merged entry — the step's submap is absent because there are no
      # named-capture keys to write.
      ctx =
        MatchContext.add_frame(
          %MatchContext{},
          %Frame{step_index: 1, step: :match, captures: ["positional"], raw_text: "x"}
        )

      assert ctx.merged == %{}
      assert match?(%MatchContext{merged: m} when not is_map_key(m, :match), ctx)
      # Positional list still lives on the frame for handlers that want it.
      assert hd(ctx.frames).captures == ["positional"]
    end
  end
end
