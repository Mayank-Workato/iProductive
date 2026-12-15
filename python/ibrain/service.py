"""ibrain: not built yet (Phase 6–7 (AI model, suggestions, summaries, coaching)). Starts, answers health.ping and reports not_built."""
from pc_common.service import Service, main as _main


class IBrainService(Service):
    app = "ibrain"

    def status(self):
        return "not_built", {"phase": "Phase 6–7 (AI model, suggestions, summaries, coaching)"}


def main(argv=None):
    _main(IBrainService, argv)
