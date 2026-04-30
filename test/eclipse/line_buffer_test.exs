defmodule Eclipse.LineBufferTest do
  use ExUnit.Case, async: true

  @moduletag :unit

  # -- line splitting --
  test "emits a complete line on \\r\\n" do
    {_state, units} = Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "Hello world\r\n")
    assert length(units) == 1
    unit = hd(units)
    assert %Eclipse.Segment{} = unit
    assert unit.type == :line
    assert unit.source == :server
    assert unit.flags == MapSet.new()
    assert unit.raw_text == "Hello world"
  end

  test "emits multiple lines when multiple \\r\\n present" do
    {_state, units} =
      Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "line one\r\nline two\r\n")

    assert length(units) == 2
    assert Enum.at(units, 0).raw_text == "line one"
    assert Enum.at(units, 1).raw_text == "line two"
    assert Enum.all?(units, &match?(%Eclipse.Segment{type: :line}, &1))
  end

  test "holds partial line in buffer without emitting" do
    {state, units} = Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "no newline yet")
    assert units == []
    assert state.buf == "no newline yet"
  end

  test "assembles line across two feed/2 calls" do
    {state1, units1} = Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "partial ")
    assert units1 == []
    {_state2, units2} = Eclipse.LineBuffer.feed(state1, "line\r\n")
    assert length(units2) == 1
    assert hd(units2).raw_text == "partial line"
  end

  # -- ANSI stripping (D-03) --
  test "strips ANSI from stripped_text, preserves in raw_text" do
    {_state, [unit]} =
      Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "\e[31mRed text\e[0m\r\n")

    assert %Eclipse.Segment{} = unit
    assert unit.raw_text == "\e[31mRed text\e[0m"
    assert unit.stripped_text == "Red text"
  end

  test "plain text has identical raw_text and stripped_text" do
    {_state, [unit]} = Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "plain text\r\n")
    assert unit.raw_text == "plain text"
    assert unit.stripped_text == "plain text"
  end

  # -- prompt detection (NET-08) --
  test "flush_as_prompt emits :prompt segment" do
    state = %Eclipse.LineBuffer{buf: "5000h, 5000m"}
    {_new_state, [unit]} = Eclipse.LineBuffer.flush_as_prompt(state)
    assert %Eclipse.Segment{} = unit
    assert unit.type == :prompt
    assert unit.source == :server
    assert unit.flags == MapSet.new()
    assert unit.raw_text == "5000h, 5000m"
  end

  test "flush_as_prompt with empty buffer emits no units" do
    {_state, units} = Eclipse.LineBuffer.flush_as_prompt(%Eclipse.LineBuffer{})
    assert units == []
  end

  test "prompt stripped_text has ANSI removed" do
    state = %Eclipse.LineBuffer{buf: "\e[32m5000h\e[0m, 5000m"}
    {_new_state, [unit]} = Eclipse.LineBuffer.flush_as_prompt(state)
    assert %Eclipse.Segment{} = unit
    assert unit.type == :prompt
    assert unit.raw_text == "\e[32m5000h\e[0m, 5000m"
    assert unit.stripped_text == "5000h, 5000m"
  end

  # -- type tagging --
  test "feed/2 emitted units have type :line and are %Eclipse.Segment{}" do
    {_state, units} = Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, "a line\r\n")
    assert hd(units).type == :line
    assert match?(%Eclipse.Segment{}, hd(units))
  end

  # -- buffer overflow guard (T-02-03-02) --
  test "buffer exceeding 64KB with no \\r\\n truncates oldest bytes" do
    # Send 65536 bytes with no \r\n — should truncate to last 65535 bytes
    overflow = :binary.copy(<<0x61>>, 65_536)
    {state, units} = Eclipse.LineBuffer.feed(%Eclipse.LineBuffer{}, overflow)
    assert units == []
    assert byte_size(state.buf) == 65_535
    # Keeps the LAST 65535 bytes (all 'a'), drops the first 1
    assert state.buf == :binary.copy(<<0x61>>, 65_535)
  end
end
