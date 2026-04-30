defmodule Eclipse.SegmentTest do
  @moduledoc """
  Phase 05.2 unit tests for **Req. 3** — `%Eclipse.Segment{}` struct.

  Covers the constructors (`line/2`, `prompt/2`, `gmcp/2`), the `gagged?/1`
  predicate, and the `encode/1` round-trip helper, per CONTEXT.md decisions
  D-16, D-17, D-18, D-19.
  """
  use ExUnit.Case, async: true
  @moduletag :segment

  describe "line/2" do
    test "constructs %Eclipse.Segment{type: :line, source: :server, flags: MapSet.new()}" do
      seg = Eclipse.Segment.line("hello", "hello")
      assert seg.type == :line
      assert seg.source == :server
      assert seg.flags == MapSet.new()
      assert seg.raw_text == "hello"
      assert seg.stripped_text == "hello"
      assert seg.header == nil
      assert seg.body == nil
    end

    test "preserves raw vs stripped text separately" do
      seg = Eclipse.Segment.line("\e[31mRed\e[0m", "Red")
      assert seg.raw_text == "\e[31mRed\e[0m"
      assert seg.stripped_text == "Red"
    end

    test "accepts an explicit :client source" do
      seg = Eclipse.Segment.line("hi", "hi", :client)
      assert seg.source == :client
    end
  end

  describe "prompt/2" do
    test "constructs %Eclipse.Segment{type: :prompt, source: :server, flags: MapSet.new()}" do
      seg = Eclipse.Segment.prompt("5000h", "5000h")
      assert seg.type == :prompt
      assert seg.source == :server
      assert seg.flags == MapSet.new()
      assert seg.raw_text == "5000h"
      assert seg.stripped_text == "5000h"
      assert seg.header == nil
      assert seg.body == nil
    end
  end

  describe "gmcp/2" do
    test "constructs %Eclipse.Segment{type: :gmcp, source: :server} with header/body, raw/stripped nil" do
      seg = Eclipse.Segment.gmcp("Char.Vitals", %{"hp" => 1234})
      assert seg.type == :gmcp
      assert seg.source == :server
      assert seg.flags == MapSet.new()
      assert seg.header == "Char.Vitals"
      assert seg.body == %{"hp" => 1234}
      assert seg.raw_text == nil
      assert seg.stripped_text == nil
    end

    test "accepts nil body for headers without payload" do
      seg = Eclipse.Segment.gmcp("Core.Ping", nil)
      assert seg.header == "Core.Ping"
      assert seg.body == nil
    end
  end

  describe "gagged?/1" do
    test "returns false for an empty MapSet" do
      seg = Eclipse.Segment.line("x", "x")
      refute Eclipse.Segment.gagged?(seg)
    end

    test "returns true when :gag is in flags" do
      seg = Eclipse.Segment.line("x", "x")
      seg = %{seg | flags: MapSet.put(seg.flags, :gag)}
      assert Eclipse.Segment.gagged?(seg)
    end

    test "returns false when other flags are present but :gag is not" do
      seg = Eclipse.Segment.line("x", "x")
      seg = %{seg | flags: MapSet.put(seg.flags, :something_else)}
      refute Eclipse.Segment.gagged?(seg)
    end

    test "returns true when :gag coexists with other flags" do
      seg = Eclipse.Segment.line("x", "x")

      seg = %{
        seg
        | flags: seg.flags |> MapSet.put(:gag) |> MapSet.put(:logged)
      }

      assert Eclipse.Segment.gagged?(seg)
    end
  end

  describe "encode/1" do
    test ":line appends \\r\\n to raw_text" do
      seg = Eclipse.Segment.line("hello world", "hello world")
      assert Eclipse.Segment.encode(seg) == "hello world\r\n"
    end

    test ":prompt returns raw_text verbatim (caller appends IAC GA/EOR per Pitfall 9)" do
      seg = Eclipse.Segment.prompt("5000h, 5000m", "5000h, 5000m")
      assert Eclipse.Segment.encode(seg) == "5000h, 5000m"
    end

    test ":gmcp with body wraps in IAC SB GMCP <header> SP <json> IAC SE" do
      seg = Eclipse.Segment.gmcp("Char.Vitals", %{"hp" => 1234})
      encoded = Eclipse.Segment.encode(seg)

      json = Jason.encode!(%{"hp" => 1234})
      expected = <<0xFF, 0xFA, 0xC9>> <> "Char.Vitals" <> " " <> json <> <<0xFF, 0xF0>>
      assert encoded == expected
    end

    test ":gmcp with nil body produces IAC SB GMCP <header> IAC SE (no space, no JSON)" do
      seg = Eclipse.Segment.gmcp("Core.Ping", nil)
      encoded = Eclipse.Segment.encode(seg)
      expected = <<0xFF, 0xFA, 0xC9>> <> "Core.Ping" <> <<0xFF, 0xF0>>
      assert encoded == expected
    end
  end
end
