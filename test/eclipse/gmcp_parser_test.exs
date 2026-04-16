defmodule Eclipse.GmcpParserTest do
  use ExUnit.Case, async: true

  @moduletag :unit

  test "parses Char.Vitals with integer JSON body" do
    result = Eclipse.GmcpParser.parse("Char.Vitals {\"hp\":1234}")
    assert result == %Eclipse.GMCP.Message{header: "Char.Vitals", body: %{"hp" => 1234}}
  end

  test "parses package name with no body" do
    result = Eclipse.GmcpParser.parse("Core.Ping")
    assert result == %Eclipse.GMCP.Message{header: "Core.Ping", body: nil}
  end

  test "parses package name with empty JSON object body" do
    result = Eclipse.GmcpParser.parse("Core.Hello {}")
    assert result == %Eclipse.GMCP.Message{header: "Core.Hello", body: %{}}
  end

  test "parses Char.Vitals with multiple fields" do
    result = Eclipse.GmcpParser.parse(~s(Char.Vitals {"hp":1000,"maxhp":5000,"mp":3000}))
    assert result.header == "Char.Vitals"
    assert result.body["hp"] == 1000
    assert result.body["maxhp"] == 5000
  end

  test "header is a binary string" do
    result = Eclipse.GmcpParser.parse("Room.Info {}")
    assert is_binary(result.header)
    assert result.header == "Room.Info"
  end
end
