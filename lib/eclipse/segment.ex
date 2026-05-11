defmodule Eclipse.Segment do
  @moduledoc """
  Unified stream-data segment carrying line/prompt/gmcp events through the
  middleware chain (Phase 05.2). Single struct shape replaces the historical
  per-type carrier types from Phase 5/5.1.

  Decisions implemented here:
    D-16: Flat-fields encoding, mostly nil per type. Pattern matching is
          direct — no tagged tuples to destructure. Per-type body fields
          (`raw_text`/`stripped_text` for `:line`/`:prompt`; `header`/`body`
          for `:gmcp`) are simply nil for the other types.
    D-17: Struct named `Eclipse.Segment` (not `Eclipse.Event`). Reason:
          "Event" overloads with Phase 7 PubSub events; this struct
          represents a stream data segment.
    D-18: `flags` is an open `MapSet` of atoms. Only `:gag` is acted on
          in 5.2 — the forward step skips emitting bytes when set.
          Middleware MAY set advisory flags freely; they are ignored
          unless someone reads them. Future flags can be added without
          struct schema changes.
    D-19: No connection-pid or generic `:meta` field. Connection context
          is implicit via `self()` (the chain runs in the
          ConnectionHandler process). Multi-connection routing concerns
          are deferred to Phase 8+.

  Fields:
    type           - :line | :prompt | :gmcp
    source         - :server | :client
    flags          - MapSet of atoms (per D-18; `MapSet.new()` at construction,
                     never nil at runtime)
    raw_text       - populated for :line, :prompt; nil for :gmcp
    stripped_text  - populated for :line, :prompt; nil for :gmcp
    header         - populated for :gmcp; nil for :line, :prompt
    body           - populated for :gmcp (or nil for headers without payload);
                     nil for :line, :prompt
    terminator     - per-segment terminator bytes for :line; nil falls back to
                     "\\r\\n" in encode/1; populated by Eclipse.LineBuffer in
                     client-direction mode (Plan 03). Phase 6 D-07.

  Constructors initialize `flags: MapSet.new()` so callers never observe a
  nil flag set. `@enforce_keys [:type, :source]` — `:flags` is set at
  construction by every public constructor and is never expected to be nil
  at runtime.
  """

  @type type :: :line | :prompt | :gmcp
  @type source :: :server | :client
  # GMCP body covers both objects (most packages — `Char.Vitals`, `Char.Login`)
  # and arrays (IRE `Core.Supports.Set`, `Char.Items.List` items). Per the IRE
  # GMCP convention, only objects and arrays appear in production traffic;
  # primitive scalars at the top level would be a protocol violation.
  @type gmcp_body :: map() | list() | nil
  @type t :: %__MODULE__{
          type: type(),
          source: source(),
          flags: MapSet.t(atom()),
          raw_text: binary() | nil,
          stripped_text: binary() | nil,
          header: binary() | nil,
          body: gmcp_body(),
          terminator: binary() | nil
        }

  # MapSet is an opaque type — Dialyzer cannot reconcile the success typing
  # of MapSet.new() (an empty %MapSet{map: %{}}) with our @spec contracts that
  # claim MapSet.t(). All four constructor specs hit this same false-positive,
  # plus GmcpParser.parse/1 returns one of these segments and inherits the
  # warning. Suppress here at the source. (Alternative: use term() for flags
  # in the spec, which loses information for static analysis without buying
  # any runtime safety.)
  @dialyzer {:no_contracts, line: 3, prompt: 3, gmcp: 3}

  @enforce_keys [:type, :source]
  defstruct type: nil,
            source: nil,
            flags: nil,
            raw_text: nil,
            stripped_text: nil,
            header: nil,
            body: nil,
            terminator: nil

  @doc """
  Construct a `:line` segment. Defaults to `source: :server`.
  """
  @spec line(binary(), binary(), source()) :: t()
  def line(raw, stripped, source \\ :server)
      when is_binary(raw) and is_binary(stripped) and source in [:server, :client] do
    %__MODULE__{
      type: :line,
      source: source,
      flags: MapSet.new(),
      raw_text: raw,
      stripped_text: stripped
    }
  end

  @doc """
  Construct a `:prompt` segment. Defaults to `source: :server`.
  """
  @spec prompt(binary(), binary(), source()) :: t()
  def prompt(raw, stripped, source \\ :server)
      when is_binary(raw) and is_binary(stripped) and source in [:server, :client] do
    %__MODULE__{
      type: :prompt,
      source: source,
      flags: MapSet.new(),
      raw_text: raw,
      stripped_text: stripped
    }
  end

  @doc """
  Construct a `:gmcp` segment. `body` is `nil` for headers without payload
  (e.g., `"Core.Ping"`), a map for object-bodied packages, or a list for
  array-bodied packages (e.g., IRE `Core.Supports.Set [..]`). Defaults to
  `source: :server`.
  """
  @spec gmcp(binary(), gmcp_body(), source()) :: t()
  def gmcp(header, body, source \\ :server)
      when is_binary(header) and (is_map(body) or is_list(body) or is_nil(body)) and
             source in [:server, :client] do
    %__MODULE__{
      type: :gmcp,
      source: source,
      flags: MapSet.new(),
      header: header,
      body: body
    }
  end

  @doc """
  Returns `true` iff the `:gag` flag is in the segment's flags MapSet
  (per D-18). False for empty flags or any flag set without `:gag`.

  Phase 05.3 D-17 (WR-04): defensive nil-flags head. All public constructors
  (`line/3`, `prompt/3`, `gmcp/3`) initialize flags via `MapSet.new()`, but
  a future contributor who builds a segment via raw struct syntax without
  the explicit flag would crash here. Belt-and-suspenders.
  """
  @spec gagged?(t()) :: boolean()
  def gagged?(%__MODULE__{flags: nil}), do: false
  def gagged?(%__MODULE__{flags: f}), do: MapSet.member?(f, :gag)

  @doc """
  Encode a segment back to wire bytes for the forward step.

    * `:line`   — appends the segment's `:terminator` to `raw_text`, falling
                  back to `\\r\\n` (RFC 854) when nil. Phase 6 D-07: client-
                  direction segments populate `:terminator` from the captured
                  terminator bytes (Mudlet sends `\\n`; some clients send
                  `\\r\\n`); server-direction segments leave it nil.
    * `:prompt` — returns `raw_text` verbatim. The caller (ConnectionHandler)
                  re-emits `IAC GA` or `IAC EOR` after this byte stream per
                  Pitfall 9. The `:terminator` field is :line-only and ignored
                  here.
    * `:gmcp`   — wraps `header` (and JSON body, if present) in
                  `<IAC SB GMCP> ... <IAC SE>` per the GMCP subnegotiation
                  envelope.
  """
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{type: :line, raw_text: raw, terminator: t}) when is_binary(raw) do
    raw <> (t || "\r\n")
  end

  def encode(%__MODULE__{type: :prompt, raw_text: raw}) when is_binary(raw), do: raw
  def encode(%__MODULE__{type: :gmcp, header: h, body: nil}), do: encode_gmcp(h, "")

  def encode(%__MODULE__{type: :gmcp, header: h, body: body}) when is_map(body) or is_list(body),
    do: encode_gmcp(h, " " <> Jason.encode!(body))

  defp encode_gmcp(header, suffix) when is_binary(header) do
    # ME-04 — RFC 855 §3 requires literal `0xFF` (IAC) bytes inside a
    # subnegotiation payload to be escaped as `0xFF 0xFF`. JSON bodies for
    # the typical GMCP packages don't contain `0xFF`, but a malicious or
    # malformed payload could; escape unconditionally so the proxy can't be
    # tricked into prematurely terminating the subneg.
    payload = header <> suffix
    <<0xFF, 0xFA, 0xC9>> <> escape_iac(payload) <> <<0xFF, 0xF0>>
  end

  @doc """
  Escape literal `0xFF` (IAC) bytes in a subnegotiation payload by doubling
  them (RFC 855 §3). Use anywhere telnet subneg payload bytes are written
  to the wire — an unescaped `0xFF` inside the payload is interpreted as
  the start of a new IAC sequence, prematurely terminating the subneg.
  """
  @spec escape_iac(binary()) :: binary()
  # WR-10 — `:binary.replace/4` runs in BIF (single linear scan, no
  # intermediate allocations). The previous recursive `<<a>> <> escape_iac(rest)`
  # form was O(n²) on payload length because each binary concat allocated
  # a new binary and copied both sides — surfaced on the connection
  # hot-path for every GMCP segment encode + every catch-all subneg encode.
  def escape_iac(bin) when is_binary(bin) do
    :binary.replace(bin, <<0xFF>>, <<0xFF, 0xFF>>, [:global])
  end
end
