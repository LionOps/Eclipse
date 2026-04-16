defmodule Eclipse.Telnet do
  @moduledoc """
  Shared telnet byte constants injected via `use Eclipse.Telnet`.

  Usage:
    use Eclipse.Telnet

  Injects the following module attributes into the calling module:
    @iac      0xFF  — Interpret As Command marker
    @sb       0xFA  — Subnegotiation Begin
    @se       0xF0  — Subnegotiation End
    @will     0xFB  — WILL option negotiation
    @wont     0xFC  — WONT option negotiation
    @cmd_do   0xFD  — DO option negotiation (@do is a reserved keyword)
    @cmd_dont 0xFE  — DONT option negotiation
    @ga       0xF9  — Go Ahead (prompt signal)
    @eor      0xEF  — End Of Record (prompt signal)
    @mccp2    0x56  — MCCP2 compression option
    @gmcp     0xC9  — GMCP structured data option
    @ttype    0x18  — Terminal Type option
    @naws     0x1F  — Negotiate About Window Size option
  """

  defmacro __using__(_opts) do
    quote do
      # Note: @do cannot be used as a module attribute name (Elixir reserved keyword).
      # We use @cmd_do and @cmd_dont instead to avoid the parse conflict.
      @iac 0xFF
      @sb 0xFA
      @se 0xF0
      @will 0xFB
      @wont 0xFC
      @cmd_do 0xFD
      @cmd_dont 0xFE
      @ga 0xF9
      @eor 0xEF
      @mccp2 0x56
      @gmcp 0xC9
      @ttype 0x18
      @naws 0x1F
    end
  end
end
