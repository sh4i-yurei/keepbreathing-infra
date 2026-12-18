"""The services' entry point: arguments, environment, check, load and serve.

It sets the offline variables and adds the service's packages before any
library is imported, so the libraries read only the pinned files. Exit codes:
0 after a clean shutdown or a passing --check, 2 for a usage error, and 3 when
an import or a load fails, a model parameter is not on the card, or the port
cannot be served. Every nonzero exit writes one line to stderr.
"""

import argparse
import importlib
import json
import os
import site
import sys

from workstation.wms_services import gliner_service, minicheck_service, server

SERVICES = {"gliner": gliner_service, "minicheck": minicheck_service}


class UsageError(Exception):
    """A command line the entry point refuses, which exits 2."""


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise UsageError(message)


def _port(value):
    if value.isdigit() and value.isascii() and 1 <= int(value) <= 65535:
        return int(value)
    raise argparse.ArgumentTypeError(f"{value!r} is not a port from 1 to 65535")


def _folder(value):
    if os.path.isdir(value):
        return value
    raise argparse.ArgumentTypeError(f"{value} is not a folder")


def _parse(argv):
    parser = _Parser(prog="wms_services", add_help=False)
    parser.add_argument("--service", required=True, choices=sorted(SERVICES))
    parser.add_argument("--packages", required=True, type=_folder)
    parser.add_argument("--hf-home", required=True, type=_folder)
    parser.add_argument("--nltk-data", required=True, type=_folder)
    parser.add_argument("--port", type=_port)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args(argv)
    if args.port is None and not args.check:
        parser.error("the following argument is required: --port")
    return args


def _fail(message):
    print("wms_services: " + server.one_line(message), file=sys.stderr)


def _prepare_process(args):
    os.environ["HF_HOME"] = args.hf_home
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    os.environ["NLTK_DATA"] = args.nltk_data
    os.environ["USE_HUB_KERNELS"] = "0"
    site.addsitedir(args.packages)


def main(argv, import_module=importlib.import_module, start=server.start):
    """Run the service the arguments name and return the exit code."""
    try:
        args = _parse(argv)
    except UsageError as error:
        _fail(error)
        return 2
    _prepare_process(args)
    module = SERVICES[args.service]
    if args.check:
        try:
            report = module.check(import_module)
        except Exception as error:
            _fail(f"{args.service} check failed: {type(error).__name__}: {error}")
            return 3
        print(json.dumps(report))
        return 0
    try:
        service = module.load(import_module)
    except Exception as error:
        _fail(f"{args.service} failed to load: {type(error).__name__}: {error}")
        return 3
    for parameter in service.parameters():
        if parameter.device.type != "cuda":
            _fail(f"{args.service} has a model parameter on {parameter.device.type}, not cuda")
            return 3
    try:
        return start(args.port, service.routes, service.torch)
    except OSError as error:
        _fail(f"cannot serve on port {args.port}: {error}")
        return 3
