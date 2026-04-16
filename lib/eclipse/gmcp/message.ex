defmodule Eclipse.GMCP.Message do
  @moduledoc """
  Structured representation of a parsed GMCP subnegotiation.

  Decisions implemented here:
    D-02: Named struct with header and body fields. Body is nil when the GMCP
          message carries no JSON payload (e.g., "Core.Ping"). Phase 3 plugin
          callbacks pattern-match against this struct type.

  Fields:
    header - the package name string, e.g. "Char.Vitals"
    body   - the JSON-decoded body as a map, or nil if no body present
  """

  @enforce_keys [:header]
  defstruct header: nil, body: nil
end
