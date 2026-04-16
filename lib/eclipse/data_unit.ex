defmodule Eclipse.DataUnit do
  @moduledoc """
  A parsed unit of server output — either a complete line or a prompt.

  Decisions implemented here:
    D-03: Two text fields populated at parse time in LineBuffer. raw_text
          preserves ANSI escape sequences for client display. stripped_text
          has ANSI removed for trigger matching in Phase 6. Downstream code
          never needs to re-compute either field.

  Fields:
    type         - :line (terminated by \\r\\n) or :prompt (terminated by IAC GA/EOR)
    raw_text     - original text with ANSI escape sequences preserved
    stripped_text - ANSI-stripped version for trigger matching
  """

  @enforce_keys [:type, :raw_text, :stripped_text]
  defstruct type: nil, raw_text: nil, stripped_text: nil
end
