defmodule Eclipse.LineBuffer do
  @moduledoc """
  Accumulates text from TelnetParser {:text, binary} events.
  Splits on \\r\\n to emit %Eclipse.Segment{type: :line} structs.
  Flushes buffered text as %Eclipse.Segment{type: :prompt} when IAC GA
  or IAC EOR is received.

  Decisions implemented here:
    D-03: Both raw_text and stripped_text are populated at emit time (not lazily).
          Trigger matching uses stripped_text; client output uses raw_text.
          ANSI stripping uses Regex.replace with a pre-compiled pattern.
    D-16/D-17 (Phase 5.2 Plan 02): emit %Eclipse.Segment{} as the unified
          line/prompt representation. Source defaults to :server; flags is
          MapSet.new(); header/body are nil for line/prompt segments.

  ANSI scope: ~r/\\e\\[[0-9;]*m/ matches SGR codes (color/bold/reset) only.
  Broader cursor/erase codes are acceptable in stripped_text for Phase 2; a
  more comprehensive pattern can be applied in Phase 6 with real MUD output.

  API:
    feed/2            — accepts text binary, returns {new_state, [%Eclipse.Segment{}]}
    flush_as_prompt/1 — flush current buffer as a prompt segment
  """

  require Logger

  # T-02-03-02: Maximum line buffer size before truncation.
  # A server that sends no \\r\\n for extended periods would grow state.buf without bound.
  # Cap at 64KB. Real MUD lines are <256 bytes; 64KB is a generous safe limit.
  # When exceeded, the OLDEST bytes are dropped (keep the last 65_535 bytes).
  @max_buf_bytes 65_535

  # ANSI pattern: matches SGR and common cursor/erase escape sequences.
  # Covers SGR (color, bold, reset) plus cursor movement (ABCDF, H) and erase (GJK).
  @ansi_pattern ~r/\e\[[0-9;]*[mGKHFJABCD]/

  defstruct buf: <<>>

  @doc """
  Feed a text binary into the buffer.
  Emits zero or more %Eclipse.Segment{type: :line} structs for each complete
  \\r\\n-terminated line. Partial lines are held in state.buf for the next call.
  """
  def feed(%__MODULE__{} = state, text) when is_binary(text) do
    combined = state.buf <> text
    emit_lines(%{state | buf: ""}, combined, [])
  end

  @doc """
  Flush the current buffer as a %Eclipse.Segment{type: :prompt}.
  Called by ConnectionHandler when TelnetParser emits {:command, :ga, nil} or
  {:command, :eor, nil}.
  Returns {new_state, []} if buffer is empty; {new_state, [%Eclipse.Segment{type: :prompt}]}
  otherwise.
  """
  def flush_as_prompt(%__MODULE__{buf: ""} = state), do: {state, []}

  def flush_as_prompt(%__MODULE__{} = state) do
    seg = make_segment(:prompt, state.buf)
    {%{state | buf: ""}, [seg]}
  end

  defp emit_lines(state, text, acc) do
    case String.split(text, "\r\n", parts: 2) do
      [rest] ->
        # No complete line yet — hold remainder in buffer.
        # T-02-03-02: Guard against unbounded buffer growth.
        # If the buffer exceeds 64KB with no \r\n, keep only the last @max_buf_bytes bytes.
        # This drops the oldest content, preserving the most recent context.
        safe_rest =
          if byte_size(rest) > @max_buf_bytes do
            Logger.warning(
              "Eclipse.LineBuffer: buffer exceeded #{@max_buf_bytes} bytes with no \\r\\n — " <>
                "truncating oldest #{byte_size(rest) - @max_buf_bytes} bytes"
            )

            binary_part(rest, byte_size(rest) - @max_buf_bytes, @max_buf_bytes)
          else
            rest
          end

        {%{state | buf: safe_rest}, Enum.reverse(acc)}

      [line, rest] ->
        seg = make_segment(:line, line)
        emit_lines(state, rest, [seg | acc])
    end
  end

  defp make_segment(type, raw_text) do
    stripped = Regex.replace(@ansi_pattern, raw_text, "")

    case type do
      :line -> Eclipse.Segment.line(raw_text, stripped)
      :prompt -> Eclipse.Segment.prompt(raw_text, stripped)
    end
  end
end
