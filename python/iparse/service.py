"""iparse: not built yet (Phase 4 (transcription, languages, translation)). Starts, answers health.ping and reports not_built."""
from pc_common.service import Service, main as _main


class IParseService(Service):
    app = "iparse"

    def status(self):
        return "not_built", {"phase": "Phase 4 (transcription, languages, translation)"}


def main(argv=None):
    _main(IParseService, argv)
