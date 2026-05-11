# Phase 6 Plan 03 un-skips these describes — Eclipse.LineBuffer now carries a
# :source field (D-06) and emits client-direction segments with their observed
# terminator captured on Segment.terminator (D-07).
defmodule Eclipse.ClientLineBufferTest do
  use ExUnit.Case, async: true

  @moduletag :unit

  describe "client-mode \\n terminator (Mudlet style)" do
    test ~S/feeding "kk\n" into %LineBuffer{source: :client} emits ONE segment with source: :client, raw_text: "kk", terminator: "\n"/ do
      {state, units} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "kk\n")

      assert length(units) == 1
      [seg] = units
      assert %Eclipse.Segment{} = seg
      assert seg.type == :line
      assert seg.source == :client
      assert seg.flags == MapSet.new()
      assert seg.raw_text == "kk"
      assert seg.terminator == "\n"
      assert state.buf == ""
      assert state.source == :client
    end

    test "feeding \"kk\\n\" into %LineBuffer{source: :client} sets stripped_text == raw_text (no ANSI on client direction)" do
      {_state, [seg]} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "kk\n")

      assert seg.raw_text == "kk"
      assert seg.stripped_text == "kk"
      assert seg.stripped_text == seg.raw_text
    end
  end

  describe "client-mode \\r\\n terminator" do
    test ~S/feeding "kk\r\n" into %LineBuffer{source: :client} emits ONE segment with terminator: "\r\n"/ do
      {_state, units} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "kk\r\n")

      assert length(units) == 1
      [seg] = units
      assert seg.type == :line
      assert seg.source == :client
      assert seg.raw_text == "kk"
      assert seg.terminator == "\r\n"
    end
  end

  describe "client-mode multi-command tolerance" do
    test ~S/feeding "kk\nkill orc\n" emits TWO segments each with terminator: "\n"/ do
      {_state, units} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "kk\nkill orc\n")

      assert length(units) == 2
      [seg1, seg2] = units
      assert seg1.raw_text == "kk"
      assert seg1.terminator == "\n"
      assert seg1.source == :client
      assert seg2.raw_text == "kill orc"
      assert seg2.terminator == "\n"
      assert seg2.source == :client
    end

    test ~S/feeding "a\nb\r\nc\n" emits THREE segments with terminators "\n", "\r\n", "\n" (mixed terminators preserved per-segment)/ do
      {_state, units} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "a\nb\r\nc\n")

      assert length(units) == 3
      [seg1, seg2, seg3] = units
      assert seg1.raw_text == "a"
      assert seg1.terminator == "\n"
      assert seg2.raw_text == "b"
      assert seg2.terminator == "\r\n"
      assert seg3.raw_text == "c"
      assert seg3.terminator == "\n"
    end
  end

  describe "client-mode partial-line buffering" do
    test "feeding \"kick\" without terminator emits zero segments and holds bytes in state.buf" do
      {state, units} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "kick")

      assert units == []
      assert state.buf == "kick"
      assert state.source == :client
    end

    test ~S/subsequent feed of " orc\n" completes the line and emits ONE segment with raw_text: "kick orc"/ do
      {state1, units1} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, "kick")

      assert units1 == []

      {state2, units2} = Eclipse.LineBuffer.feed(state1, " orc\n")

      assert length(units2) == 1
      [seg] = units2
      assert seg.raw_text == "kick orc"
      assert seg.terminator == "\n"
      assert seg.source == :client
      assert state2.buf == ""
    end
  end

  describe "client-mode buffer overflow guard" do
    test "buffer exceeding 64KB with no terminator truncates oldest bytes (mirrors server-mode @max_buf_bytes guard)" do
      overflow = :binary.copy(<<0x61>>, 65_536)

      {state, units} =
        Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{source: :client}, overflow)

      assert units == []
      assert byte_size(state.buf) == 65_535
      # Keeps the LAST 65535 bytes (all 'a'), drops the first 1
      assert state.buf == :binary.copy(<<0x61>>, 65_535)
    end
  end
end
