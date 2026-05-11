defmodule Eclipse.LineBuffer do
  @moduledoc """
  Bidirectional line buffer for the Eclipse middleware pipeline.

  Two modes are selected via the `:source` field on the struct:

    * `:server` (default) — preserves Phase 5.2 behavior:
      - splits accumulated text on `\\r\\n` ONLY
      - strips ANSI from `stripped_text` (preserves in `raw_text`)
      - emits segments with `terminator: nil` (callers fall back to
        `\\r\\n` in `Eclipse.Segment.encode/1`)
      - `flush_as_prompt/1` emits `%Eclipse.Segment{type: :prompt}`
        when IAC GA / IAC EOR is observed by the caller
    * `:client` (Phase 6 D-06) — client-direction line splitting:
      - splits on `\\n` OR `\\r\\n` (per Pitfall 7 — Mudlet sends `\\n`,
        some clients send `\\r\\n`); the matched terminator is captured
      - skips ANSI stripping (clients do not send ANSI); `stripped_text`
        is set equal to `raw_text`
      - emits segments with `:terminator` set to the captured bytes
        (`"\\n"` or `"\\r\\n"`) per D-07, so the proxy can re-emit the
        client's exact terminator to the MUD via `Segment.encode/1`
      - `flush_as_prompt/1` is server-direction only and raises
        `ArgumentError` if called on a client-mode buffer; client-direction
        prompts are out of scope for Phase 6 (clients don't emit IAC GA /
        IAC EOR)

  Decisions implemented here:
    D-03 (Phase 5.2): Both raw_text and stripped_text are populated at emit
          time. Trigger matching uses stripped_text; client output uses
          raw_text.
    D-16/D-17 (Phase 5.2 Plan 02): emit %Eclipse.Segment{} as the unified
          line/prompt representation. flags is MapSet.new(); header/body
          are nil for line/prompt segments.
    D-06 (Phase 6): single bidirectional `Eclipse.LineBuffer` carries a
          `:source` field rather than introducing a separate
          `Eclipse.ClientLineBuffer` module. Avoids two near-duplicate
          modules and keeps the Plan 06 wiring identical for both
          directions.
    D-07 (Phase 6): client-direction segments populate
          `Eclipse.Segment.terminator` with the matched bytes so
          `Segment.encode/1` round-trips the terminator back to the MUD
          verbatim. Server-direction segments leave `terminator: nil`.
    Pitfall 7 (RESEARCH): client-direction split uses `Regex.run(~r/\\r?\\n/,
          text, return: :index)` to capture both terminator position AND
          its byte length; binary slicing isolates the data, terminator,
          and remainder without re-allocating intermediate strings.

  ANSI scope (server mode): `~r/\\e\\[[0-9;]*m/` matches SGR codes
  (color/bold/reset). Broader cursor/erase codes are also stripped per the
  pre-compiled `@ansi_pattern`.

  API:
    feed/2            — accepts text binary, returns {new_state, [%Eclipse.Segment{}]}.
                        Dispatches on state.source (:server or :client).
    flush_as_prompt/1 — flush current buffer as a prompt segment.
                        Server-direction only — raises on client mode.
  """

  require Logger

  # T-02-03-02: Maximum line buffer size before truncation.
  # A peer that sends no terminator for extended periods would grow state.buf
  # without bound. Cap at 64KB. Real MUD lines and client commands are <256
  # bytes; 64KB is a generous safe limit. When exceeded, the OLDEST bytes are
  # dropped (keep the last 65_535 bytes).
  @max_buf_bytes 65_535

  # ANSI pattern (server mode only): matches SGR and common cursor/erase escape
  # sequences. Covers SGR (color, bold, reset) plus cursor movement (ABCDF, H)
  # and erase (GJK).
  @ansi_pattern ~r/\e\[[0-9;]*[mGKHFJABCD]/

  @type source :: :server | :client
  @type t :: %__MODULE__{
          buf: binary(),
          source: source(),
          dropped_bytes: non_neg_integer()
        }

  # WR-09: `dropped_bytes` accumulates total bytes truncated by the
  # @max_buf_bytes overflow guard since construction. Each truncation
  # event also emits a Logger.warning so a peer dripping data above the
  # cap without a terminator is visible (the previous code only warned
  # when a SINGLE feed exceeded the cap; a slow drip past 64KB went
  # silent because the comparison was on the combined-text size, which
  # is held at 65_535 once truncated).
  defstruct buf: <<>>, source: :server, dropped_bytes: 0

  @doc """
  Feed a text binary into the buffer.

  Server-mode: emits zero or more `%Eclipse.Segment{type: :line}` structs for
  each complete `\\r\\n`-terminated line. Partial lines are held in `state.buf`.

  Client-mode (D-06): emits zero or more `%Eclipse.Segment{type: :line,
  source: :client, terminator: ...}` structs for each complete `\\n`-or-`\\r\\n`
  terminated command. Partial commands are held in `state.buf`.
  """
  def feed(%__MODULE__{source: :server} = state, text) when is_binary(text) do
    combined = state.buf <> text
    emit_lines_server(%{state | buf: ""}, combined, [])
  end

  def feed(%__MODULE__{source: :client} = state, text) when is_binary(text) do
    combined = state.buf <> text
    emit_lines_client(%{state | buf: ""}, combined, [])
  end

  @doc """
  Flush the current buffer as a `%Eclipse.Segment{type: :prompt}`.
  Called by ConnectionHandler when TelnetParser emits `{:command, :ga, nil}` or
  `{:command, :eor, nil}`.

  Server-direction only — raises `ArgumentError` if invoked on a client-mode
  buffer. Client-direction prompts are out of scope for Phase 6 (clients do
  not emit IAC GA / IAC EOR).
  """
  def flush_as_prompt(%__MODULE__{source: :client}) do
    raise ArgumentError,
          "Eclipse.LineBuffer.flush_as_prompt/1 is server-direction only; " <>
            "client-direction prompts are out of scope for Phase 6"
  end

  def flush_as_prompt(%__MODULE__{buf: ""} = state), do: {state, []}

  def flush_as_prompt(%__MODULE__{} = state) do
    seg = make_server_segment(:prompt, state.buf)
    {%{state | buf: ""}, [seg]}
  end

  # -- Server-mode emitter (preserves 5.2 behavior verbatim) --

  defp emit_lines_server(state, text, acc) do
    case String.split(text, "\r\n", parts: 2) do
      [rest] ->
        # No complete line yet — hold remainder in buffer.
        # T-02-03-02: Guard against unbounded buffer growth.
        # If the buffer exceeds 64KB with no \r\n, keep only the last
        # @max_buf_bytes bytes. This drops the oldest content, preserving the
        # most recent context.
        if byte_size(rest) > @max_buf_bytes do
          dropped = byte_size(rest) - @max_buf_bytes
          new_total = state.dropped_bytes + dropped

          Logger.warning(
            "Eclipse.LineBuffer: buffer exceeded #{@max_buf_bytes} bytes with no \\r\\n — " <>
              "truncating oldest #{dropped} bytes (cumulative dropped: #{new_total})"
          )

          safe_rest = binary_part(rest, byte_size(rest) - @max_buf_bytes, @max_buf_bytes)
          {%{state | buf: safe_rest, dropped_bytes: new_total}, Enum.reverse(acc)}
        else
          {%{state | buf: rest}, Enum.reverse(acc)}
        end

      [line, rest] ->
        seg = make_server_segment(:line, line)
        emit_lines_server(state, rest, [seg | acc])
    end
  end

  defp make_server_segment(type, raw_text) do
    stripped = Regex.replace(@ansi_pattern, raw_text, "")

    case type do
      :line -> Eclipse.Segment.line(raw_text, stripped)
      :prompt -> Eclipse.Segment.prompt(raw_text, stripped)
    end
  end

  # -- Client-mode emitter (Phase 6 D-06 / Pitfall 7) --

  defp emit_lines_client(state, text, acc) do
    # D-06 / Pitfall 7: split on either `\n` or `\r\n` and capture the matched
    # terminator bytes via :index so we can binary_part out the data, the
    # terminator, and the remainder without intermediate string allocation.
    case Regex.run(~r/\r?\n/, text, return: :index) do
      nil ->
        # No terminator yet — hold remainder in buffer with overflow guard.
        # Mirror server-mode @max_buf_bytes behavior: drop the OLDEST bytes
        # if buffer exceeds 64KB. WR-09: track cumulative dropped bytes on
        # the struct so a peer dripping data above the cap is visible across
        # successive truncations (the per-feed warning fires each time the
        # combined text is over the cap, but a slow drip pattern needs the
        # cumulative count to surface in observability).
        if byte_size(text) > @max_buf_bytes do
          dropped = byte_size(text) - @max_buf_bytes
          new_total = state.dropped_bytes + dropped

          Logger.warning(
            "Eclipse.LineBuffer (client): buffer exceeded #{@max_buf_bytes} bytes with no terminator — " <>
              "truncating oldest #{dropped} bytes (cumulative dropped: #{new_total})"
          )

          safe_rest = binary_part(text, byte_size(text) - @max_buf_bytes, @max_buf_bytes)
          {%{state | buf: safe_rest, dropped_bytes: new_total}, Enum.reverse(acc)}
        else
          {%{state | buf: text}, Enum.reverse(acc)}
        end

      [{pos, len}] ->
        line = binary_part(text, 0, pos)
        terminator = binary_part(text, pos, len)
        rest = binary_part(text, pos + len, byte_size(text) - pos - len)
        seg = make_client_segment(line, terminator)
        emit_lines_client(state, rest, [seg | acc])
    end
  end

  # Client-direction: no ANSI strip (clients don't send ANSI) — stripped_text
  # equals raw_text. Terminator captured per D-07 lets Segment.encode/1
  # re-emit the bytes verbatim to the MUD.
  defp make_client_segment(raw_text, terminator)
       when is_binary(raw_text) and is_binary(terminator) do
    %Eclipse.Segment{
      type: :line,
      source: :client,
      flags: MapSet.new(),
      raw_text: raw_text,
      stripped_text: raw_text,
      terminator: terminator
    }
  end
end
