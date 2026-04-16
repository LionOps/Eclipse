defmodule Eclipse.GmcpParser do
  @moduledoc """
  Parses GMCP subnegotiation payloads into Eclipse.GMCP.Message structs.

  Decisions implemented here:
    D-02: Defines the GMCP parsing step. Returns Eclipse.GMCP.Message structs
          whose type is locked in this phase for Phase 3 plugin pattern-matching.
          Actual dispatch to plugins is deferred to Phase 7.

  GMCP payload format: "Package.Name {json_body}" or "Package.Name" (no body).

  Error handling: Jason.decode! raises on malformed JSON. The caller
  (ConnectionHandler.process_server_events) wraps this in a try/rescue so that
  a bad GMCP payload does not crash ConnectionHandler (see Plan 04, T-02-04-02).
  """

  @doc """
  Parse a raw GMCP subnegotiation binary into an Eclipse.GMCP.Message.

  Returns %Eclipse.GMCP.Message{header: binary(), body: map() | nil}.
  Raises Jason.DecodeError on malformed JSON body — caller is responsible
  for rescue (see ConnectionHandler.process_server_events).
  """
  def parse(payload) when is_binary(payload) do
    case String.split(payload, " ", parts: 2) do
      [header] ->
        %Eclipse.GMCP.Message{header: header, body: nil}

      [header, json_body] ->
        %Eclipse.GMCP.Message{header: header, body: Jason.decode!(json_body)}
    end
  end
end
