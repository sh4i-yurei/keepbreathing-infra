"""The services' entry point prepares the environment, checks and loads.

Requirement 2 of slice 04: cli.main sets the offline variables and adds the
service's packages before it imports any library, refuses bad arguments with
exit 2, answers --check without loading a model, and exits 3 when a model fails
to load or any of its parameters is not on the card.
"""

import json
import os
import runpy
import sys
from pathlib import Path
from types import ModuleType, SimpleNamespace

import pytest

from workstation.wms_services import cli

ROOT = Path(__file__).resolve().parents[2]
MAIN = ROOT / "workstation" / "wms_services" / "__main__.py"
VARIABLES = (
    "HF_HOME", "HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "NLTK_DATA", "USE_HUB_KERNELS",
)


def parameter(device):
    return SimpleNamespace(device=SimpleNamespace(type=device))


class Modules:
    """Fake libraries for both services. The first import snapshots the process."""

    def __init__(self):
        self.imported = []
        self.environ_at_first_import = None
        self.path_at_first_import = None
        self.fail_import = None
        self.fail_load = None
        self.gliner_devices = ["cuda", "cuda"]
        self.minicheck_devices = ["cuda", "cuda"]
        self.loaded = []
        modules = self

        class Model:
            def parameters(self):
                return iter(parameter(d) for d in modules.gliner_devices)

            # A check that read any other path would see only the card.
            model = SimpleNamespace(parameters=lambda: iter([parameter("cuda")]))

        class GLiNER:
            @classmethod
            def from_pretrained(cls, name, **kwargs):
                modules.loaded.append(("gliner", name, kwargs))
                if modules.fail_load:
                    raise modules.fail_load
                return Model()

        class Auto:
            @classmethod
            def from_pretrained(cls, *args, **kwargs):
                return SimpleNamespace(parameters=lambda: iter(parameter(d) for d in modules.minicheck_devices))

        inference = ModuleType("minicheck.inference")
        inference.AutoModelForSeq2SeqLM = Auto

        class MiniCheck:
            def __init__(self, model_name, cache_dir):
                modules.loaded.append(("minicheck", model_name, cache_dir))
                if modules.fail_load:
                    raise modules.fail_load
                hf_model = inference.AutoModelForSeq2SeqLM.from_pretrained("x", cache_dir=None, device_map="auto")
                self.model = SimpleNamespace(model=hf_model, parameters=lambda: iter([parameter("cuda")]))

            def parameters(self):
                return iter([parameter("cuda")])

        minicheck = ModuleType("minicheck.minicheck")
        minicheck.MiniCheck = MiniCheck
        self.torch = SimpleNamespace(
            __version__="2.11.0+cu128",
            cuda=SimpleNamespace(
                OutOfMemoryError=type("OutOfMemoryError", (RuntimeError,), {}),
                empty_cache=lambda: None,
                is_available=lambda: True,
            ),
        )
        self.table = {
            "torch": self.torch,
            "gliner": SimpleNamespace(__version__="0.2.30", GLiNER=GLiNER),
            "nltk": SimpleNamespace(__version__="3.10.4"),
            "minicheck.inference": inference,
            "minicheck.minicheck": minicheck,
        }

    def import_module(self, name):
        if self.environ_at_first_import is None:
            self.environ_at_first_import = dict(os.environ)
            self.path_at_first_import = list(sys.path)
        self.imported.append(name)
        if name == self.fail_import:
            raise ImportError(f"No module named '{name}'")
        return self.table[name]


class Starts:
    def __init__(self, result=0, error=None):
        self.calls = []
        self.result = result
        self.error = error

    def __call__(self, port, routes, torch):
        self.calls.append((port, routes, torch))
        if self.error:
            raise self.error
        return self.result


@pytest.fixture(autouse=True)
def restore_process(monkeypatch):
    for name in VARIABLES:
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setattr(sys, "path", list(sys.path))


@pytest.fixture
def folders(tmp_path):
    names = {"packages": tmp_path / "env", "hf": tmp_path / "hf", "nltk": tmp_path / "nltk"}
    for path in names.values():
        path.mkdir()
    return names


@pytest.fixture
def modules():
    return Modules()


def arguments(folders, service="gliner", port="8500", extra=()):
    argv = [
        "--service", service,
        "--packages", str(folders["packages"]),
        "--hf-home", str(folders["hf"]),
        "--nltk-data", str(folders["nltk"]),
    ]
    if port is not None:
        argv += ["--port", port]
    return argv + list(extra)


def one_line(capsys):
    captured = capsys.readouterr()
    assert captured.err.count("\n") == 1
    assert captured.err.startswith("wms_services: ")
    assert captured.err.endswith("\n")
    return captured


# V1


@pytest.mark.parametrize("service", ["gliner", "minicheck"])
def test_environment_and_packages_are_ready_before_the_first_import(folders, modules, monkeypatch, service):
    monkeypatch.setenv("HF_HUB_OFFLINE", "0")
    monkeypatch.setenv("TRANSFORMERS_OFFLINE", "0")
    monkeypatch.setenv("HF_HUB_DISABLE_TELEMETRY", "0")
    starts = Starts()
    assert cli.main(arguments(folders, service), import_module=modules.import_module, start=starts) == 0
    environ = modules.environ_at_first_import
    assert environ["HF_HOME"] == str(folders["hf"])
    assert environ["HF_HUB_OFFLINE"] == "1"
    assert environ["TRANSFORMERS_OFFLINE"] == "1"
    assert environ["HF_HUB_DISABLE_TELEMETRY"] == "1"
    assert environ["NLTK_DATA"] == str(folders["nltk"])
    assert str(folders["packages"]) in modules.path_at_first_import


# Slice 05 H1: transformers fetches compiled kernels from the Hub for a model on
# the card unless USE_HUB_KERNELS is false, and it treats an unset variable as
# YES. So the entry point sets 0 whether or not the variable is already there.


@pytest.mark.parametrize("preset", ["YES", None], ids=["preset-yes", "unset"])
@pytest.mark.parametrize("service", ["gliner", "minicheck"])
def test_hub_kernels_are_off_before_the_first_import(folders, modules, monkeypatch, service, preset):
    if preset is not None:
        monkeypatch.setenv("USE_HUB_KERNELS", preset)
    assert cli.main(arguments(folders, service), import_module=modules.import_module, start=Starts()) == 0
    assert modules.environ_at_first_import.get("USE_HUB_KERNELS") == "0"


def test_packages_are_added_as_a_site_folder(folders, modules, tmp_path):
    extra = tmp_path / "from-pth"
    extra.mkdir()
    (folders["packages"] / "extra.pth").write_text(str(extra) + "\n")
    cli.main(arguments(folders), import_module=modules.import_module, start=Starts())
    assert str(extra) in modules.path_at_first_import


# V2


@pytest.mark.parametrize(
    "change",
    [
        lambda argv, f: argv[:1] + ["llama"] + argv[2:],
        lambda argv, f: argv[2:],
        lambda argv, f: argv[:2] + argv[4:],
        lambda argv, f: argv[:4] + argv[6:],
        lambda argv, f: argv[:6] + argv[8:],
        lambda argv, f: argv[:8],
        lambda argv, f: argv[:9] + ["0"],
        lambda argv, f: argv[:9] + ["65536"],
        lambda argv, f: argv[:9] + ["-1"],
        lambda argv, f: argv[:9] + ["port"],
        lambda argv, f: argv[:9] + ["\u0668\u0665\u0662\u0661"],
        lambda argv, f: argv[:3] + [str(f["packages"] / "missing")] + argv[4:],
        lambda argv, f: argv[:5] + [str(f["hf"] / "missing")] + argv[6:],
        lambda argv, f: argv[:7] + [str(f["nltk"] / "missing")] + argv[8:],
        lambda argv, f: argv[:3] + [str(f["packages"].parent / "file")] + argv[4:],
        lambda argv, f: argv + ["--verbose"],
        lambda argv, f: argv + ["--help"],
        lambda argv, f: argv + ["extra"],
    ],
    ids=[
        "unknown-service", "no-service", "no-packages", "no-hf-home", "no-nltk-data", "no-port",
        "port-0", "port-65536", "port-negative", "port-text", "port-non-ascii-digits", "packages-missing",
        "hf-home-missing", "nltk-data-missing", "packages-is-a-file", "unknown-option", "help", "extra-argument",
    ],
)
def test_usage_errors_return_2_with_one_line_and_import_nothing(folders, modules, capsys, change):
    (folders["packages"].parent / "file").write_text("")
    starts = Starts()
    result = cli.main(change(arguments(folders), folders), import_module=modules.import_module, start=starts)
    assert result == 2
    one_line(capsys)
    assert modules.imported == []
    assert starts.calls == []
    for name in VARIABLES:
        assert name not in os.environ


def test_usage_error_names_the_cause(folders, modules, capsys):
    argv = arguments(folders)
    argv[1] = "llama"
    cli.main(argv, import_module=modules.import_module, start=Starts())
    assert "llama" in one_line(capsys).err
    cli.main(arguments(folders, port="65536"), import_module=modules.import_module, start=Starts())
    assert "65536" in one_line(capsys).err
    cli.main(arguments(folders, port=None), import_module=modules.import_module, start=Starts())
    assert one_line(capsys).err == "wms_services: the following argument is required: --port\n"
    missing = folders["hf"] / "missing"
    argv = arguments(folders)
    argv[5] = str(missing)
    cli.main(argv, import_module=modules.import_module, start=Starts())
    assert str(missing) in one_line(capsys).err


@pytest.mark.parametrize("port", ["1", "65535"])
def test_ports_at_the_edges_are_accepted(folders, modules, port):
    starts = Starts()
    assert cli.main(arguments(folders, port=port), import_module=modules.import_module, start=starts) == 0
    assert starts.calls[0][0] == int(port)


# V3


def test_check_prints_versions_and_loads_nothing(folders, modules, capsys):
    starts = Starts()
    assert cli.main(arguments(folders, port=None, extra=["--check"]), import_module=modules.import_module, start=starts) == 0
    captured = capsys.readouterr()
    assert json.loads(captured.out) == {"torch": "2.11.0+cu128", "gliner": "0.2.30", "cuda_available": True}
    assert captured.out.count("\n") == 1
    assert captured.err == ""
    assert sorted(modules.imported) == ["gliner", "torch"]
    assert modules.loaded == []
    assert starts.calls == []
    assert modules.environ_at_first_import["HF_HUB_OFFLINE"] == "1"
    # Slice 05 H2: --check imports the libraries with hub kernels already off.
    assert modules.environ_at_first_import.get("USE_HUB_KERNELS") == "0"


def test_check_for_minicheck_loads_nothing_even_with_a_port(folders, modules, capsys):
    starts = Starts()
    result = cli.main(arguments(folders, "minicheck", extra=["--check"]), import_module=modules.import_module, start=starts)
    assert result == 0
    assert json.loads(capsys.readouterr().out) == {"torch": "2.11.0+cu128", "nltk": "3.10.4", "cuda_available": True}
    assert "minicheck.minicheck" in modules.imported
    assert modules.loaded == []
    assert starts.calls == []
    assert modules.environ_at_first_import.get("USE_HUB_KERNELS") == "0"


@pytest.mark.parametrize("service,library", [("gliner", "gliner"), ("minicheck", "nltk"), ("minicheck", "minicheck.minicheck")])
def test_check_returns_3_when_an_import_fails(folders, modules, capsys, service, library):
    modules.fail_import = library
    result = cli.main(arguments(folders, service, port=None, extra=["--check"]), import_module=modules.import_module, start=Starts())
    assert result == 3
    captured = one_line(capsys)
    assert captured.err == f"wms_services: {service} check failed: ImportError: No module named {library!r}\n"
    assert captured.out == ""


# V4


@pytest.mark.parametrize("service", ["gliner", "minicheck"])
def test_load_failure_returns_3_and_opens_no_port(folders, modules, capsys, service):
    modules.fail_load = RuntimeError("CUDA error: no kernel image\nis available")
    starts = Starts()
    assert cli.main(arguments(folders, service), import_module=modules.import_module, start=starts) == 3
    assert one_line(capsys).err == f"wms_services: {service} failed to load: RuntimeError: CUDA error: no kernel image is available\n"
    assert starts.calls == []


def test_import_failure_while_loading_returns_3(folders, modules, capsys):
    modules.fail_import = "gliner"
    starts = Starts()
    assert cli.main(arguments(folders), import_module=modules.import_module, start=starts) == 3
    one_line(capsys)
    assert starts.calls == []


@pytest.mark.parametrize("device", ["cpu", "meta"])
@pytest.mark.parametrize("service,attribute", [("gliner", "gliner_devices"), ("minicheck", "minicheck_devices")])
def test_a_parameter_off_the_card_returns_3_and_opens_no_port(folders, modules, capsys, service, attribute, device):
    setattr(modules, attribute, ["cuda", device, "cuda"])
    starts = Starts()
    assert cli.main(arguments(folders, service), import_module=modules.import_module, start=starts) == 3
    err = one_line(capsys).err
    assert device in err
    assert starts.calls == []


@pytest.mark.parametrize("service,path", [("gliner", "/predict"), ("minicheck", "/score")])
def test_a_loaded_service_is_served_on_its_port(folders, modules, capsys, service, path):
    starts = Starts()
    assert cli.main(arguments(folders, service, port="8521"), import_module=modules.import_module, start=starts) == 0
    (port, routes, torch), = starts.calls
    assert port == 8521
    assert set(routes) == {path}
    assert torch is modules.torch
    assert capsys.readouterr().err == ""


def test_a_port_that_cannot_be_bound_returns_3(folders, modules, capsys):
    starts = Starts(error=OSError(98, "Address already in use"))
    assert cli.main(arguments(folders), import_module=modules.import_module, start=starts) == 3
    err = one_line(capsys).err
    assert "cannot serve on port 8500" in err
    assert "Address already in use" in err


def test_main_returns_what_the_server_returns(folders, modules):
    assert cli.main(arguments(folders), import_module=modules.import_module, start=Starts(result=0)) == 0


# __main__.py


def test_main_script_puts_the_repository_first_and_exits_with_main(monkeypatch):
    seen = []

    def fake_main(argv):
        seen.append((argv, list(sys.path)))
        return 7

    monkeypatch.setattr(cli, "main", fake_main)
    monkeypatch.setattr(sys, "argv", [str(MAIN), "--service", "gliner"])
    with pytest.raises(SystemExit) as stopped:
        runpy.run_path(str(MAIN), run_name="__main__")
    assert stopped.value.code == 7
    assert seen == [(["--service", "gliner"], seen[0][1])]
    assert seen[0][1][0] == str(ROOT)


def test_main_script_does_nothing_when_imported(monkeypatch):
    called = []
    monkeypatch.setattr(cli, "main", lambda argv: called.append(argv))
    before = list(sys.path)
    runpy.run_path(str(MAIN), run_name="not_main")
    assert called == []
    assert sys.path == before
