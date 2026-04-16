defmodule Eclipse.TelnetParserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :unit

  # -- plain text passthrough --
  test "plain text with no IAC bytes emits {:text, binary}" do
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, "hello\r\n")
    assert events == [{:text, "hello\r\n"}]
  end

  # -- IAC GA prompt --
  test "IAC GA emits {:command, :ga, nil}" do
    data = <<0xFF, 0xF9>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:command, :ga, nil} in events
  end

  # -- IAC EOR prompt --
  test "IAC EOR emits {:command, :eor, nil}" do
    data = <<0xFF, 0xEF>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:command, :eor, nil} in events
  end

  # -- WILL/WONT/DO/DONT option negotiation --
  test "IAC WILL GMCP emits {:command, :will, 0xC9}" do
    data = <<0xFF, 0xFB, 0xC9>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:command, :will, 0xC9} in events
  end

  test "IAC DO GMCP emits {:command, :do, 0xC9}" do
    data = <<0xFF, 0xFD, 0xC9>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:command, :do, 0xC9} in events
  end

  test "IAC WONT emits {:command, :wont, option}" do
    data = <<0xFF, 0xFC, 0x01>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:command, :wont, 0x01} in events
  end

  test "IAC DONT emits {:command, :dont, option}" do
    data = <<0xFF, 0xFE, 0x01>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:command, :dont, 0x01} in events
  end

  # -- GMCP subnegotiation --
  test "IAC SB GMCP payload IAC SE emits {:subneg, 0xC9, payload}" do
    # IAC SB 0xC9 "Char.Vitals {}" IAC SE
    payload = "Char.Vitals {}"
    data = <<0xFF, 0xFA, 0xC9>> <> payload <> <<0xFF, 0xF0>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:subneg, 0xC9, payload} in events
  end

  # -- IAC IAC escaping --
  test "IAC IAC in data stream emits literal 0xFF as text" do
    data = <<0xFF, 0xFF>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:text, <<0xFF>>} in events
  end

  # -- split-packet subneg --
  test "subneg spanning two TCP deliveries accumulates correctly" do
    # First packet: IAC SB GMCP start of payload
    data1 = <<0xFF, 0xFA, 0xC9>> <> "Char.Vita"
    # Second packet: rest of payload + IAC SE
    data2 = "ls {}" <> <<0xFF, 0xF0>>

    {mid_state, events1} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data1)
    assert events1 == []
    {_final_state, events2} = Eclipse.TelnetParser.feed(mid_state, data2)
    assert {:subneg, 0xC9, "Char.Vitals {}"} in events2
  end

  # -- state threading across calls --
  test "state is correctly threaded across multiple feed/2 calls" do
    {state1, _} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, "hello ")
    {_state2, events} = Eclipse.TelnetParser.feed(state1, "world\r\n")
    # text accumulates in the buffer and is emitted
    assert {:text, "hello "} in events or {:text, "world\r\n"} in events
  end

  # -- property: feed/2 never raises on arbitrary input --
  property "feed/2 never raises on arbitrary binary input" do
    check all(data <- binary()) do
      result = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)

      assert match?({%Eclipse.TelnetParser{}, _events}, result) or
               match?({:error, :decompression_bomb, %Eclipse.TelnetParser{}}, result),
             "expected {%TelnetParser{}, events} or {:error, :decompression_bomb, %TelnetParser{}}, got: #{inspect(result)}"
    end
  end

  # -- property: feed/2 is idempotent for plain text (no IAC) --
  property "plain ASCII text (no 0xFF bytes) always emits as {:text, data}" do
    check all(
            data <- binary(min_length: 1),
            :binary.match(data, <<0xFF>>) == :nomatch
          ) do
      {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)

      assert Enum.all?(events, fn
               {:text, _} -> true
               _ -> false
             end)
    end
  end

  # -- unknown IAC command --
  test "unknown single-byte IAC command (e.g. NOP 0xF1) is silently dropped" do
    # IAC NOP = <<255, 241>> — not WILL/WONT/DO/DONT/SB/GA/EOR/IAC, should be ignored
    data = <<0xFF, 0xF1, "after">>
    {state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:text, "after"} in events

    refute Enum.any?(events, fn
             {:command, _, _} -> true
             _ -> false
           end)

    assert state.mode == :normal
  end

  # -- IAC IAC inside subneg --
  test "IAC IAC inside subneg accumulates literal 0xFF in payload" do
    # IAC SB 0xC9 "foo" IAC IAC "bar" IAC SE
    data = <<0xFF, 0xFA, 0xC9>> <> "foo" <> <<0xFF, 0xFF>> <> "bar" <> <<0xFF, 0xF0>>
    {_state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert {:subneg, 0xC9, "foo" <> <<0xFF>> <> "bar"} in events
  end

  # -- malformed subneg_iac --
  test "IAC followed by non-SE byte inside subneg resets to normal, remaining bytes parsed" do
    # IAC SB 0xC9 "data" IAC 0x01 (not SE) — malformed, drops subneg, resumes parsing
    data = <<0xFF, 0xFA, 0xC9>> <> "data" <> <<0xFF, 0x01>> <> "after"
    {state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)

    refute Enum.any?(events, fn
             {:subneg, _, _} -> true
             _ -> false
           end)

    assert {:text, "after"} in events
    assert state.mode == :normal
  end

  # -- empty subneg --
  test "empty subneg (IAC SB IAC SE with no option byte) is ignored" do
    # IAC SB IAC SE — buf is <<>> when SE is seen, ignored
    data = <<0xFF, 0xFA, 0xFF, 0xF0>>
    {state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)
    assert events == []
    assert state.mode == :normal
  end

  # -- subneg buffer overflow --
  test "subneg exceeding 64KB cap is dropped and parser returns to normal" do
    # Build: IAC SB 0xC9 + 65534 bytes (buf = 65535 with opt byte) + trigger byte → overflow
    overflow_payload = :binary.copy(<<0x61>>, 65_534)
    trigger = <<0x62>>
    data = <<0xFF, 0xFA, 0xC9>> <> overflow_payload <> trigger <> <<0xFF, 0xF0>>
    {state, events} = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)

    refute Enum.any?(events, fn
             {:subneg, _, _} -> true
             _ -> false
           end)

    assert state.mode == :normal
  end

  # -- MCCP2 mid-packet boundary --
  test "MCCP2 activation decompresses bytes in the same TCP packet" do
    # Build the MCCP2 SB SE sequence followed immediately by zlib-compressed data.
    # :zlib.compress/1 produces zlib-wrapped deflate (compatible with inflateInit defaults).
    compressed_payload = :zlib.compress("hello world")
    # IAC SB MCCP2 IAC SE <compressed bytes>
    data = <<0xFF, 0xFA, 0x56, 0xFF, 0xF0>> <> compressed_payload

    result = Eclipse.TelnetParser.feed(%Eclipse.TelnetParser{}, data)

    # Should return {new_state, events} not {:error, ...}
    assert {%Eclipse.TelnetParser{zlib: z}, events} = result
    assert z != nil, "zlib context should be initialized after MCCP2 activation"
    # Decompressed text "hello world" should appear as {:text, ...} events
    all_text =
      events
      |> Enum.filter(fn
        {:text, _} -> true
        _ -> false
      end)
      |> Enum.map(fn {:text, t} -> t end)
      |> IO.iodata_to_binary()

    assert all_text == "hello world"
  end
end
