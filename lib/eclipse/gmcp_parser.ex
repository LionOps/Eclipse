defmodule Eclipse.GmcpParser do
  @moduledoc """
  Parses GMCP subnegotiation payloads into %Eclipse.Segment{type: :gmcp} structs.

  Decisions implemented here:
    D-02: Defines the GMCP parsing step. Returns parsed Segments whose
          type is locked for plugin pattern-matching downstream.
    D-16/D-17 (Phase 5.2 Plan 02): emit %Eclipse.Segment{type: :gmcp,
          source: :server, header:, body:} as the unified GMCP-on-the-wire
          representation that flows through the middleware chain.

  GMCP payload format: "Package.Name {json_body}" or "Package.Name" (no body).

  Error handling (per threat-model T-05.2-02-02 mitigation): malformed JSON
  in the body is coerced to body: nil so a hostile MUD cannot crash the
  proxy with bad GMCP. The header is preserved either way; downstream code
  can decide whether body: nil means "no payload sent" or "payload was
  malformed" (currently both flow through the same code path).
  """

  require Logger

  # Inherits the same MapSet opaque-contract false-positive as Eclipse.Segment
  # constructors (see lib/eclipse/segment.ex @dialyzer note). The empty MapSet
  # produced by Eclipse.Segment.gmcp/3 is opaque, so any spec that returns
  # Eclipse.Segment.t() trips Dialyzer's contract_with_opaque check.
  @dialyzer {:no_contracts, parse: 1}

  @doc """
  Parse a raw GMCP subnegotiation binary into an %Eclipse.Segment{type: :gmcp}.

  Returns %Eclipse.Segment{type: :gmcp, source: :server, header: binary,
  body: map | nil}. Never raises — malformed JSON results in body: nil.
  """
  @spec parse(binary()) :: Eclipse.Segment.t()
  def parse(payload) when is_binary(payload) do
    case String.split(payload, " ", parts: 2) do
      [header] ->
        Eclipse.Segment.gmcp(header, nil)

      [header, json_body] ->
        case Jason.decode(json_body) do
          {:ok, body} when is_map(body) or is_list(body) ->
            # Object bodies are the common case (Char.Vitals, Char.Login).
            # Array bodies are valid IRE GMCP — Core.Supports.Set ships an
            # array of "Package N" version strings; Char.Items.List ships
            # an array of item maps; many discoverable IRE packages return
            # arrays. Without preserving the body the MUD never learns which
            # packages the client subscribed to and detailed feeds stay off.
            Eclipse.Segment.gmcp(header, body)

          {:ok, decoded} ->
            # Top-level scalar (string, number, boolean) — protocol violation
            # per IRE GMCP convention. Preserve header, drop body, log for
            # visibility.
            Logger.debug(
              "Eclipse.GmcpParser: scalar JSON body dropped — " <>
                "package=#{inspect(header)}, body=#{inspect(decoded)}"
            )

            Eclipse.Segment.gmcp(header, nil)

          {:error, _reason} ->
            # Malformed JSON: preserve header, body: nil. Hostile MUD
            # protection per T-05.2-02-02. (No log — malformed JSON is
            # already implicitly a wire-protocol violation; logging every
            # malformed packet would amplify a deliberate flood.)
            Eclipse.Segment.gmcp(header, nil)
        end
    end
  end
end
