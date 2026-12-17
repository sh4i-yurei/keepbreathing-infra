"""The MiniCheck service loads the whole model onto the card and checks requests.

Requirement 5 of slice 04: MiniCheck's own loader asks for device_map="auto",
which quietly moves layers to the CPU when the card is busy. While the service
builds MiniCheck, and only then, a stand-in replaces the loader's class and
sends every layer to cuda:0. /score accepts equal-length lists of 1 to 16
non-empty strings and returns one label and probability per pair.
"""

import http.client
import json
import signal
import threading
from types import ModuleType, SimpleNamespace

import pytest

from workstation.wms_services import cli, minicheck_service, server


class Scalar:
    """A number that json cannot write, like a numpy or torch scalar."""

    def __init__(self, value):
        self.value = value

    def __index__(self):
        return int(self.value)

    def __int__(self):
        return int(self.value)

    def __float__(self):
        return float(self.value)


def parameter(device):
    return SimpleNamespace(device=SimpleNamespace(type=device))


class Library:
    """Fake torch, nltk and the two MiniCheck modules the service imports."""

    def __init__(self):
        self.real_calls = []
        self.constructed = []
        self.score_calls = []
        self.during = []
        self.inner_cache_dir = "/hf/hub"
        self.inner_args = ()
        self.inner_kwargs = {}
        self.include_device_map = True
        self.raise_on_build = None
        self.devices = ["cuda", "cuda"]
        self.score_result = ([], [], [], [])
        library = self

        class RealAuto:
            @classmethod
            def from_pretrained(cls, *args, **kwargs):
                library.real_calls.append((args, kwargs))
                return SimpleNamespace(parameters=lambda: iter(parameter(d) for d in library.devices))

        self.RealAuto = RealAuto
        self.inference = ModuleType("minicheck.inference")
        self.inference.AutoModelForSeq2SeqLM = RealAuto

        class MiniCheck:
            def __init__(self, model_name, cache_dir):
                library.constructed.append({"model_name": model_name, "cache_dir": cache_dir})
                # MiniCheck's Inferencer reads the module attribute when it runs, as line 40 does.
                auto = library.inference.AutoModelForSeq2SeqLM
                library.during.append(auto)
                loader_kwargs = {"cache_dir": library.inner_cache_dir, **library.inner_kwargs}
                if library.include_device_map:
                    loader_kwargs["device_map"] = "auto"
                hf_model = auto.from_pretrained(
                    "lytang/MiniCheck-Flan-T5-Large", *library.inner_args, **loader_kwargs
                )
                if library.raise_on_build:
                    raise library.raise_on_build
                self.model = SimpleNamespace(
                    model=hf_model, parameters=lambda: iter([parameter("cuda")])
                )

            def parameters(self):
                return iter([parameter("cuda")])

            def score(self, docs, claims, chunk_size=None):
                library.score_calls.append({"docs": docs, "claims": claims, "chunk_size": chunk_size})
                return library.score_result

        self.minicheck = ModuleType("minicheck.minicheck")
        self.minicheck.MiniCheck = MiniCheck
        self.torch = SimpleNamespace(
            __version__="2.11.0+cu128",
            cuda=SimpleNamespace(
                OutOfMemoryError=type("OutOfMemoryError", (RuntimeError,), {}),
                empty_cache=lambda: None,
                is_available=lambda: False,
            ),
        )
        self.nltk = SimpleNamespace(__version__="3.10.4")
        self.imported = []

    def import_module(self, name):
        self.imported.append(name)
        return {
            "torch": self.torch,
            "nltk": self.nltk,
            "minicheck.inference": self.inference,
            "minicheck.minicheck": self.minicheck,
        }[name]


@pytest.fixture
def library():
    return Library()


# V11


def test_load_builds_flan_t5_large_with_the_default_cache(library):
    minicheck_service.load(library.import_module)
    assert library.constructed == [{"model_name": "flan-t5-large", "cache_dir": None}]


def test_the_loader_is_replaced_while_building_and_sends_everything_to_the_card(library):
    service = minicheck_service.load(library.import_module)
    assert library.real_calls == [
        (("lytang/MiniCheck-Flan-T5-Large",), {"cache_dir": "/hf/hub", "device_map": {"": "cuda:0"}})
    ]
    assert library.during[0] is not library.RealAuto
    assert library.inference.AutoModelForSeq2SeqLM is library.RealAuto
    assert service.torch is library.torch
    assert set(service.routes) == {"/score"}


def test_loader_uses_cuda_when_library_omits_device_map(library):
    library.include_device_map = False
    minicheck_service.load(library.import_module)
    assert library.real_calls == [
        (("lytang/MiniCheck-Flan-T5-Large",), {"cache_dir": "/hf/hub", "device_map": {"": "cuda:0"}})
    ]


def test_the_stand_in_passes_every_other_argument_unchanged(library):
    library.inner_args = ("extra",)
    library.inner_kwargs = {"revision": "c3f6482d"}
    library.inner_cache_dir = None
    minicheck_service.load(library.import_module)
    assert library.real_calls == [
        (
            ("lytang/MiniCheck-Flan-T5-Large", "extra"),
            {"cache_dir": None, "device_map": {"": "cuda:0"}, "revision": "c3f6482d"},
        )
    ]


def test_the_original_loader_is_restored_when_building_raises(library):
    library.raise_on_build = OSError("no weights")
    with pytest.raises(OSError, match="no weights"):
        minicheck_service.load(library.import_module)
    assert library.inference.AutoModelForSeq2SeqLM is library.RealAuto
    assert library.during[0] is not library.RealAuto


def test_main_returns_3_and_serves_nothing_when_building_raises(library, monkeypatch, tmp_path, capsys):
    monkeypatch.setattr(cli.os, "environ", dict(cli.os.environ))
    monkeypatch.setattr(cli.sys, "path", list(cli.sys.path))
    library.raise_on_build = OSError("no weights")
    started = []
    result = cli.main(
        [
            "--service", "minicheck",
            "--packages", str(tmp_path),
            "--hf-home", str(tmp_path),
            "--nltk-data", str(tmp_path),
            "--port", "8500",
        ],
        import_module=library.import_module,
        start=lambda *args: started.append(args),
    )
    assert result == 3
    assert started == []
    assert library.inference.AutoModelForSeq2SeqLM is library.RealAuto
    err = capsys.readouterr().err
    assert err.count("\n") == 1 and "no weights" in err


def test_parameters_are_read_from_the_transformers_model(library):
    library.devices = ["cuda", "cpu"]
    service = minicheck_service.load(library.import_module)
    assert [p.device.type for p in service.parameters()] == ["cuda", "cpu"]


def test_check_reports_versions_without_loading(library):
    assert minicheck_service.check(library.import_module) == {
        "torch": "2.11.0+cu128",
        "nltk": "3.10.4",
        "cuda_available": False,
    }
    assert "minicheck.minicheck" in library.imported
    assert library.constructed == []


# V12


def test_two_pairs_return_two_results_in_order(library):
    library.score_result = ([Scalar(1), Scalar(0)], [Scalar(0.9754), Scalar(0.0168)], ["chunk"], [[0.9], [0.1]])
    route = minicheck_service.load(library.import_module).routes["/score"]
    answer = route.call(route.prepare({"docs": ["d1", "d2"], "claims": ["c1", "c2"]}))
    assert library.score_calls == [{"docs": ["d1", "d2"], "claims": ["c1", "c2"], "chunk_size": None}]
    assert answer == {
        "results": [
            {"label": 1, "support_prob": 0.9754},
            {"label": 0, "support_prob": 0.0168},
        ]
    }
    assert type(answer["results"][0]["label"]) is int
    assert type(answer["results"][0]["support_prob"]) is float
    json.dumps(answer)


def test_score_lists_of_different_lengths_fail_instead_of_dropping_results(library):
    library.score_result = ([1, 0], [0.97], [], [])
    route = minicheck_service.load(library.import_module).routes["/score"]
    with pytest.raises(ValueError):
        route.call(route.prepare({"docs": ["d1", "d2"], "claims": ["c1", "c2"]}))


def test_16_pairs_are_accepted(library):
    library.score_result = ([1] * 16, [0.5] * 16, [], [])
    route = minicheck_service.load(library.import_module).routes["/score"]
    answer = route.call(route.prepare({"docs": ["d"] * 16, "claims": ["c"] * 16}))
    assert len(answer["results"]) == 16


@pytest.mark.parametrize(
    "body,message",
    [
        ({"claims": ["c"]}, "docs must be a list of 1 to 16 non-empty strings"),
        ({"docs": [], "claims": []}, "docs must be a list of 1 to 16 non-empty strings"),
        ({"docs": "d", "claims": ["c"]}, "docs must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d"] * 17, "claims": ["c"] * 17}, "docs must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d", ""], "claims": ["c", "c"]}, "docs must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d", 3], "claims": ["c", "c"]}, "docs must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d"]}, "claims must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d"], "claims": []}, "claims must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d"] * 16, "claims": ["c"] * 17}, "claims must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d", "d"], "claims": ["c", ""]}, "claims must be a list of 1 to 16 non-empty strings"),
        ({"docs": ["d", "d"], "claims": ["c"]}, "docs and claims must have the same length"),
    ],
)
def test_bad_lists_are_400_and_nothing_is_scored(library, body, message):
    route = minicheck_service.load(library.import_module).routes["/score"]
    with pytest.raises(server.RequestError) as caught:
        route.prepare(body)
    assert caught.value.status == 400
    assert caught.value.body == {"error": message}
    assert library.score_calls == []


def test_score_over_http(library):
    library.score_result = ([1], [0.97], [], [])
    service = minicheck_service.load(library.import_module)
    httpd = server.make_server(0, service.routes, service.torch, 2)
    handlers = {}
    thread = threading.Thread(
        target=server.serve, args=(httpd, lambda signum, handler: handlers.setdefault(signum, handler))
    )
    thread.start()
    try:
        connection = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=5)
        connection.request("POST", "/score", json.dumps({"docs": ["d"], "claims": ["c"]}))
        response = connection.getresponse()
        assert response.status == 200
        assert json.loads(response.read()) == {"results": [{"label": 1, "support_prob": 0.97}]}
        connection.close()
    finally:
        handlers[signal.SIGTERM](signal.SIGTERM, None)
        thread.join(10)
    assert not thread.is_alive()
