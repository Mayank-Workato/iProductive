"""iconnect: not built yet (Phase 8–9 (Gmail, Slack, Calendar, MCP knowledge servers)). Starts, answers health.ping and reports not_built."""
from pc_common.service import Service, main as _main


class IConnectService(Service):
    app = "iconnect"

    def status(self):
        return "not_built", {"phase": "Phase 8–9 (Gmail, Slack, Calendar, MCP knowledge servers)"}


def main(argv=None):
    _main(IConnectService, argv)
