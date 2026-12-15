"""icapture: not built yet (Phase 3 (call detection, screenshots, captions)). Starts, answers health.ping and reports not_built."""
from pc_common.service import Service, main as _main


class ICaptureService(Service):
    app = "icapture"

    def status(self):
        return "not_built", {"phase": "Phase 3 (call detection, screenshots, captions)"}


def main(argv=None):
    _main(ICaptureService, argv)
