"""istore: not built yet (Phase 2 (encrypted store)). Starts, answers health.ping and reports not_built."""
from pc_common.service import Service, main as _main


class IStoreService(Service):
    app = "istore"

    def status(self):
        return "not_built", {"phase": "Phase 2 (encrypted store)"}


def main(argv=None):
    _main(IStoreService, argv)
