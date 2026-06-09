defmodule Eclipse.BT.StateProvider do
  @moduledoc """
  Contract for game-state plugins that contribute a named domain to Eclipse.BT.Model.

  Implement this behaviour and call `Eclipse.BT.Loop.register_state_provider/1` from
  `eclipse_init/1` to participate in model assembly before each tick.

  ## Callbacks

  - `domain/0` — returns a compile-time atom identifying this provider's key in the
    Model (e.g. `:balance`, `:combat`). Must be unique across all registered providers.
    Collision is last-write-wins (documentation only — no runtime enforcement).

  - `build/1` — assembles game state from ETS or local process state for the
    given connection pid. The returned value is placed at `domain/0` in the Model via
    `Map.put/3`.

  ## Hot-path constraint

  `build/1` MUST NOT call `GenServer.call/2` or any blocking operation. It runs
  inside the Loop GenServer on every prompt tick. Read from ETS or your own process
  state only. This is a hard invariant from CLAUDE.md.

  ## Scope

  This module ships the contract only. The Aetolia-specific StateProvider
  implementation lands in a later phase.
  """

  @callback domain() :: atom()
  @callback build(conn_pid :: pid()) :: term()
end
