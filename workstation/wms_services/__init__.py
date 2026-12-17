"""GLiNER and MiniCheck as local HTTP services that llama-swap starts on call.

The workstation's installer copies this package next to a pinned Python and one
locked environment per service. llama-swap runs __main__.py with --service and
a port, and stops it when the service has been idle for its time to live.
"""
