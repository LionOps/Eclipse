defmodule Eclipse.TelnetParser do
  @moduledoc """
  Pure-function telnet IAC state machine with MCCP2 zlib streaming decompression.

  Decisions implemented here:
    D-01: Two instances of this module's state are held by ConnectionHandler — one
          for the server direction and one for the client direction. Both directions
          share this same pure parser module.
    D-04: MCCP2 zlib state lives inside this FSM because mid-packet boundary
          handling (remaining bytes in the same TCP packet are already compressed
          after SB MCCP2 SE) cannot be cleanly separated from the IAC parser state.

  Public API:
    feed/2 — accepts a %TelnetParser{} state and a binary.
             Returns {new_state, [event]} on success.
             Returns {:error, :decompression_bomb} if MCCP2 output exceeds 1MB.

  Events emitted:
    {:text, binary}                              — decoded text data
    {:command, :ga | :eor, nil}                 — prompt signals
    {:command, :will | :wont | :do | :dont, opt} — option negotiation commands
    {:subneg, option_byte, data_binary}          — subnegotiation payloads
  """

  require Logger
  use Eclipse.Telnet

  # Security guard: max decompressed bytes per TCP delivery (T-02-02-02).
  # Normal MUD traffic is <64KB. 1MB is a safe upper bound before signaling
  # a decompression bomb to the caller.
  @max_decompressed_bytes 1_048_576

  defstruct mode: :normal,
            buf: <<>>,
            option_cmd: nil,
            option_state: %{},
            zlib: nil

  @doc """
  Feed raw bytes into the parser state machine.

  Returns `{new_state, [event]}` on success, or `{:error, :decompression_bomb}`
  if MCCP2 decompression output exceeds 1MB (security guard T-02-02-02).
  """
  def feed(%__MODULE__{zlib: nil} = state, data) when is_binary(data) do
    feed_bytes(state, data, [])
  end

  def feed(%__MODULE__{zlib: z} = state, data) when is_binary(data) do
    decompressed = IO.iodata_to_binary(:zlib.inflate(z, data))

    # T-02-02-02: Decompression bomb guard.
    # A malicious server could send a tiny compressed payload that expands to gigabytes.
    # Cap at 1MB per TCP delivery. ConnectionHandler.handle_info must pattern-match
    # on {:error, :decompression_bomb} and call {:stop, :decompression_bomb, state}.
    if byte_size(decompressed) > @max_decompressed_bytes do
      Logger.warning(
        "Eclipse.TelnetParser: decompression bomb detected — " <>
          "#{byte_size(decompressed)} bytes after inflate (limit #{@max_decompressed_bytes}). " <>
          "Stopping connection."
      )

      # Return state alongside the error so the caller can close the zlib context via
      # terminate/2. Without this, the zlib NIF handle leaks because handle_info stores
      # the pre-feed server_parser (which may have zlib: nil if MCCP2 was activated in
      # this delivery) while the open context lives only in this discarded state.
      {:error, :decompression_bomb, state}
    else
      feed_bytes(state, decompressed, [])
    end
  end

  # ---------------------------------------------------------------------------
  # Private: feed_bytes/3 — FSM transitions via binary pattern matching
  # ---------------------------------------------------------------------------

  # Base case: no more bytes — flush any buffered text and return accumulated events.
  # Text in :normal mode buf is only emitted on IAC or end-of-input to avoid
  # fragmented {:text, _} events for every byte. Flushing here ensures callers
  # see text emitted even when no IAC follows in the same TCP delivery.
  defp feed_bytes(%{mode: :normal} = state, <<>>, acc) do
    acc = flush_text(state, acc)
    {%{state | buf: <<>>}, Enum.reverse(acc)}
  end

  defp feed_bytes(state, <<>>, acc), do: {state, Enum.reverse(acc)}

  # :normal mode — IAC byte starts a command sequence
  defp feed_bytes(%{mode: :normal} = state, <<@iac, rest::binary>>, acc) do
    acc = flush_text(state, acc)
    feed_bytes(%{state | mode: :iac, buf: <<>>}, rest, acc)
  end

  # :normal mode — accumulate regular text bytes
  defp feed_bytes(%{mode: :normal} = state, <<byte, rest::binary>>, acc) do
    feed_bytes(%{state | buf: state.buf <> <<byte>>}, rest, acc)
  end

  # :iac mode — SB starts subnegotiation
  defp feed_bytes(%{mode: :iac} = state, <<@sb, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :subneg, buf: <<>>}, rest, acc)
  end

  # :iac mode — GA (prompt signal)
  defp feed_bytes(%{mode: :iac} = state, <<@ga, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, [{:command, :ga, nil} | acc])
  end

  # :iac mode — EOR (prompt signal)
  defp feed_bytes(%{mode: :iac} = state, <<@eor, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, [{:command, :eor, nil} | acc])
  end

  # :iac mode — IAC IAC = literal 0xFF text byte
  defp feed_bytes(%{mode: :iac} = state, <<@iac, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, [{:text, <<0xFF>>} | acc])
  end

  # :iac mode — WILL: need option byte next
  defp feed_bytes(%{mode: :iac} = state, <<@will, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :option, option_cmd: :will, buf: <<>>}, rest, acc)
  end

  # :iac mode — WONT: need option byte next
  defp feed_bytes(%{mode: :iac} = state, <<@wont, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :option, option_cmd: :wont, buf: <<>>}, rest, acc)
  end

  # :iac mode — DO: need option byte next
  defp feed_bytes(%{mode: :iac} = state, <<@cmd_do, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :option, option_cmd: :do, buf: <<>>}, rest, acc)
  end

  # :iac mode — DONT: need option byte next
  defp feed_bytes(%{mode: :iac} = state, <<@cmd_dont, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :option, option_cmd: :dont, buf: <<>>}, rest, acc)
  end

  # :iac mode — other single-byte commands (ignore, return to :normal)
  defp feed_bytes(%{mode: :iac} = state, <<_cmd, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, acc)
  end

  # :option mode — receive the option byte and dispatch
  defp feed_bytes(%{mode: :option, option_cmd: cmd} = state, <<opt, rest::binary>>, acc) do
    event = {:command, cmd, opt}
    feed_bytes(%{state | mode: :normal, option_cmd: nil, buf: <<>>}, rest, [event | acc])
  end

  # :subneg mode — IAC byte inside subneg transitions to :subneg_iac
  defp feed_bytes(%{mode: :subneg} = state, <<@iac, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :subneg_iac}, rest, acc)
  end

  # :subneg mode — T-02-02-01: subneg buffer cap at 64KB.
  # Prevents unbounded memory growth from a server that sends a huge subneg without SE.
  # This clause must appear BEFORE the normal accumulation clause.
  defp feed_bytes(%{mode: :subneg, buf: buf} = state, <<_byte, rest::binary>>, acc)
       when byte_size(buf) >= 65_535 do
    Logger.warning(
      "Eclipse.TelnetParser: subneg buffer exceeded 64KB — dropping connection subneg data"
    )

    # Drop the entire subneg: reset to :normal and consume the rest
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, acc)
  end

  # :subneg mode — accumulate subneg data bytes (within size limit)
  defp feed_bytes(%{mode: :subneg} = state, <<byte, rest::binary>>, acc) do
    feed_bytes(%{state | buf: state.buf <> <<byte>>}, rest, acc)
  end

  # :subneg_iac mode — SE ends the subnegotiation; dispatch the subneg event
  defp feed_bytes(%{mode: :subneg_iac} = state, <<@se, rest::binary>>, acc) do
    # First byte of buf is the option code; remainder is the payload data
    case state.buf do
      <<opt, data::binary>> ->
        dispatch_subneg(state, opt, data, rest, acc)

      <<>> ->
        # Empty subneg — ignore
        feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, acc)
    end
  end

  # :subneg_iac mode — IAC IAC inside subneg = literal 0xFF subneg data byte
  defp feed_bytes(%{mode: :subneg_iac} = state, <<@iac, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :subneg, buf: state.buf <> <<0xFF>>}, rest, acc)
  end

  # :subneg_iac mode — unexpected byte (malformed subneg) — drop and return to :normal
  defp feed_bytes(%{mode: :subneg_iac} = state, <<_byte, rest::binary>>, acc) do
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, acc)
  end

  # ---------------------------------------------------------------------------
  # Private: dispatch_subneg/5 — handles MCCP2 activation vs. regular subneg
  # ---------------------------------------------------------------------------

  # MCCP2 subneg: activate zlib inflate context and route remaining bytes through feed/2.
  # CRITICAL: remaining bytes in this TCP packet are already compressed.
  # Call feed/2 (not feed_bytes/3) so the MCCP2-active decompression path is used.
  defp dispatch_subneg(state, @mccp2, _data, remaining_bytes, acc) do
    if state.zlib, do: :zlib.close(state.zlib)
    z = :zlib.open()
    :zlib.inflateInit(z)
    new_state = %{state | zlib: z, mode: :normal, buf: <<>>}

    case feed(new_state, remaining_bytes) do
      {:error, :decompression_bomb, bomb_state} ->
        {:error, :decompression_bomb, bomb_state}

      {final_state, new_events} ->
        {final_state, Enum.reverse(acc) ++ new_events}
    end
  end

  defp dispatch_subneg(state, opt, data, rest, acc) do
    event = {:subneg, opt, data}
    feed_bytes(%{state | mode: :normal, buf: <<>>}, rest, [event | acc])
  end

  # ---------------------------------------------------------------------------
  # Private: flush_text/2 — emits {:text, buf} if buffer is non-empty
  # ---------------------------------------------------------------------------

  defp flush_text(%{buf: <<>>}, acc), do: acc
  defp flush_text(%{buf: buf}, acc), do: [{:text, buf} | acc]
end
