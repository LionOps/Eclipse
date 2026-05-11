defmodule Eclipse.GmcpParserTest do
  use ExUnit.Case, async: true

  @moduletag :unit

  test "parses Char.Vitals with integer JSON body" do
    result = Eclipse.GmcpParser.parse("Char.Vitals {\"hp\":1234}")
    assert %Eclipse.Segment{} = result
    assert result.type == :gmcp
    assert result.source == :server
    assert result.flags == MapSet.new()
    assert result.header == "Char.Vitals"
    assert result.body == %{"hp" => 1234}
  end

  test "parses package name with no body" do
    result = Eclipse.GmcpParser.parse("Core.Ping")
    assert %Eclipse.Segment{} = result
    assert result.type == :gmcp
    assert result.header == "Core.Ping"
    assert result.body == nil
  end

  test "parses package name with empty JSON object body" do
    result = Eclipse.GmcpParser.parse("Core.Hello {}")
    assert %Eclipse.Segment{} = result
    assert result.header == "Core.Hello"
    assert result.body == %{}
  end

  test "parses Char.Vitals with multiple fields" do
    result = Eclipse.GmcpParser.parse(~s(Char.Vitals {"hp":1000,"maxhp":5000,"mp":3000}))
    assert %Eclipse.Segment{type: :gmcp} = result
    assert result.header == "Char.Vitals"
    assert result.body["hp"] == 1000
    assert result.body["maxhp"] == 5000
  end

  test "header is a binary string" do
    result = Eclipse.GmcpParser.parse("Room.Info {}")
    assert is_binary(result.header)
    assert result.header == "Room.Info"
  end

  test "malformed JSON body returns Segment with body: nil (preserves header)" do
    # Plan 02: parse/1 must NOT raise — malformed JSON falls back to body: nil
    # so a hostile MUD cannot crash the proxy with bad GMCP. This mirrors the
    # try/rescue currently in connection_handler.ex but pushes the responsibility
    # into the parser itself per the threat model T-05.2-02-02 mitigation.
    result = Eclipse.GmcpParser.parse("Char.Vitals {bad json")
    assert %Eclipse.Segment{type: :gmcp} = result
    assert result.header == "Char.Vitals"
    assert result.body == nil
  end

  test "scalar JSON body (number) is dropped with body: nil" do
    # Top-level scalars are a protocol violation per IRE GMCP convention —
    # all real packages send objects or arrays. Header preserved, body nil.
    result = Eclipse.GmcpParser.parse("Char.Vitals 42")
    assert %Eclipse.Segment{type: :gmcp} = result
    assert result.header == "Char.Vitals"
    assert result.body == nil
  end

  test "array body is preserved (IRE Core.Supports.Set)" do
    # Live regression: Mudlet's `Core.Supports.Set ["Char 1", ...]` package
    # subscription was being stripped of its array body, leaving Aetolia
    # unable to enable detailed GMCP feeds for the requested packages.
    body = ["Char 1", "Char.Skills 1", "Char.Items 1", "Room 1"]

    result =
      Eclipse.GmcpParser.parse(
        ~s(Core.Supports.Set ["Char 1","Char.Skills 1","Char.Items 1","Room 1"])
      )

    assert %Eclipse.Segment{type: :gmcp} = result
    assert result.header == "Core.Supports.Set"
    assert result.body == body
  end

  test "array body of integers is preserved" do
    result = Eclipse.GmcpParser.parse(~s(Char.Vitals [1,2,3]))
    assert %Eclipse.Segment{type: :gmcp} = result
    assert result.header == "Char.Vitals"
    assert result.body == [1, 2, 3]
  end
end
