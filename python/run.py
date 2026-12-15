"""Starts one Python app: python -I run.py <app> [--home DIR] [--stderr]"""
import importlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, "vendor")]

if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: run.py <istore|icapture|iparse|ibrain|iconnect> [--home DIR]")
    name = sys.argv[1]
    module = "pc_common.selfcheck" if name == "selfcheck" else f"{name}.service"
    importlib.import_module(module).main(sys.argv[2:])
