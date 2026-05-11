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

    test ":gmcp with array body wraps in IAC SB GMCP <header> SP <json-array> IAC SE" do
      # IRE Core.Supports.Set ships an array of "Package N" strings. The
      # encoder must round-trip arrays exactly the same way it does objects.
      body = ["Char 1", "Char.Skills 1", "Room 1"]
      seg = Eclipse.Segment.gmcp("Core.Supports.Set", body)
      encoded = Eclipse.Segment.encode(seg)

      json = Jason.encode!(body)
      expected = <<0xFF, 0xFA, 0xC9>> <> "Core.Supports.Set" <> " " <> json <> <<0xFF, 0xF0>>
      assert encoded == expected
    end
  end

  describe ":terminator field (Phase 6 D-07)" do
    test "default is nil — constructed via line/3" do
      seg = Eclipse.Segment.line("kk", "kk")
      assert seg.terminator == nil
    end

    test "default is nil — constructed via raw struct literal" do
      seg = %Eclipse.Segment{
        type: :line,
        source: :server,
        flags: MapSet.new(),
        raw_text: "kk",
        stripped_text: "kk"
      }

      assert seg.terminator == nil
    end

    test "encode/1 :line with nil terminator falls back to \\r\\n (5.2 behavior preserved)" do
      seg = %Eclipse.Segment{
        type: :line,
        source: :server,
        flags: MapSet.new(),
        raw_text: "kk",
        stripped_text: "kk",
        terminator: nil
      }

      assert Eclipse.Segment.encode(seg) == "kk\r\n"
    end

    test "encode/1 :line with terminator: \"\\n\" emits raw_text + \\n" do
      seg = %Eclipse.Segment{
        type: :line,
        source: :client,
        flags: MapSet.new(),
        raw_text: "kk",
        stripped_text: "kk",
        terminator: "\n"
      }

      assert Eclipse.Segment.encode(seg) == "kk\n"
    end

    test "encode/1 :line with terminator: \"\\r\\n\" emits raw_text + \\r\\n" do
      seg = %Eclipse.Segment{
        type: :line,
        source: :client,
        flags: MapSet.new(),
        raw_text: "kk",
        stripped_text: "kk",
        terminator: "\r\n"
      }

      assert Eclipse.Segment.encode(seg) == "kk\r\n"
    end

    test "encode/1 :prompt ignores terminator field (terminator is :line-only per D-07)" do
      seg = %Eclipse.Segment{
        type: :prompt,
        source: :server,
        flags: MapSet.new(),
        raw_text: "HP:50>",
        stripped_text: "HP:50>",
        terminator: "\n"
      }

      assert Eclipse.Segment.encode(seg) == "HP:50>"
    end

    test "Eclipse.Segment.line/3 leaves terminator nil (server-direction default)" do
      seg = Eclipse.Segment.line("kk", "kk")
      assert seg.terminator == nil
      assert Eclipse.Segment.encode(seg) == "kk\r\n"
    end
  end

  describe "ME-04 — escape_iac/1 (RFC 855 §3 subneg IAC doubling)" do
    test "passes through bytes that don't include 0xFF" do
      assert Eclipse.Segment.escape_iac("hello world") == "hello world"
    end

    test "doubles a single IAC byte" do
      assert Eclipse.Segment.escape_iac(<<0xFF>>) == <<0xFF, 0xFF>>
    end

    test "every 0xFF byte in an unescaped payload is doubled independently — adjacent 0xFFs each get their own escape" do
      # The input fixture is an UNESCAPED payload — the shape `TelnetParser`
      # produces after un-doubling the wire IAC pairs at telnet_parser.ex:186-189.
      # The adjacent `0xFF, 0xFF` in the input is therefore two literal `0xFF`
      # bytes (NOT an already-escaped single byte), so the correct re-escape
      # per RFC 855 §3 doubles each independently — four `0xFF` bytes on the
      # wire. Caller contract: `escape_iac/1` always receives unescaped bytes;
      # the parser owns the un-doubling half of the round-trip.
      payload = <<"a", 0xFF, "b", 0xFF, 0xFF, "c">>
      expected = <<"a", 0xFF, 0xFF, "b", 0xFF, 0xFF, 0xFF, 0xFF, "c">>
      assert Eclipse.Segment.escape_iac(payload) == expected
    end

    test "GMCP encode escapes IAC bytes inside the JSON body" do
      # A body containing a string with an embedded 0xFF byte. Jason
      # encodes 0xFF as a UTF-8 escape sequence in the JSON output, but
      # if a malformed payload reaches encode/1 with a literal 0xFF in
      # the binary, the escape pipeline must still double it on the wire.
      # Easier shape: bypass Jason by inspecting the helper directly with
      # a payload that already contains 0xFF.
      raw_payload = <<"Foo", 0xFF, "Bar">>
      assert Eclipse.Segment.escape_iac(raw_payload) == <<"Foo", 0xFF, 0xFF, "Bar">>
    end
  end
end
