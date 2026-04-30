ExUnit.start(exclude: [:benchmark, :pipeline_legacy])
Mox.defmock(Eclipse.MockTransport, for: Eclipse.Transport)
Mox.defmock(Eclipse.MockPlugin, for: Eclipse.Plugin)
