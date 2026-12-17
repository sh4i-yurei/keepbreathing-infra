"""The GLiNER service checks every request before the model sees it.

Requirement 4 of slice 04: the model loads from the pinned snapshot onto the
card, /predict accepts only well-formed text, labels and threshold, refuses a
text longer than the model reads instead of letting GLiNER cut it silently,
and returns exactly five fields per entity in the model's order.
"""

import http.client
import json
import signal
import threading
from types import SimpleNamespace

import pytest

from workstation.wms_services import gliner_service, server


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


class FakeModel:
    def __init__(self, max_len=384, entities=None):
        self.config = SimpleNamespace(max_len=max_len)
        self.data_processor = SimpleNamespace(words_splitter=self.split)
        self.split_texts = []
        self.calls = []
        self.entities = entities or []

    def split(self, text):
        self.split_texts.append(text)
        position = 0
        for word in text.split():
            start = text.index(word, position)
            position = start + len(word)
            yield word, start, position

    def predict_entities(self, text, labels, **kwargs):
        self.calls.append({"text": text, "labels": labels, **kwargs})
        return self.entities

    def parameters(self):
        return iter([])


class FakeGLiNER:
    loads = []

    @classmethod
    def from_pretrained(cls, name, **kwargs):
        cls.loads.append((name, kwargs))
        return cls.model


def fake_modules(model):
    torch = SimpleNamespace(
        __version__="2.11.0+cu128",
        cuda=SimpleNamespace(
            OutOfMemoryError=type("OutOfMemoryError", (RuntimeError,), {}),
            empty_cache=lambda: None,
            is_available=lambda: True,
        ),
    )
    gliner_class = type("GLiNER", (FakeGLiNER,), {"loads": [], "model": model})
    gliner = SimpleNamespace(__version__="0.2.30", GLiNER=gliner_class)
    modules = {"torch": torch, "gliner": gliner}
    imported = []

    def import_module(name):
        imported.append(name)
        return modules[name]

    return import_module, imported, torch, gliner_class


@pytest.fixture
def model():
    return FakeModel(
        entities=[
            {"start": Scalar(0), "end": Scalar(3), "text": "hub", "label": "host", "score": Scalar(0.91), "class_probs": {"host": 0.91}},
            {"start": 11, "end": 16, "text": "Alice", "label": "person", "score": 0.6},
        ]
    )


@pytest.fixture
def service(model):
    import_module, _, _, _ = fake_modules(model)
    return gliner_service.load(import_module)


def refused(route, body):
    with pytest.raises(server.RequestError) as caught:
        route.prepare(body)
    return caught.value


# Loading


def test_load_reads_the_pinned_model_onto_the_card(model):
    import_module, imported, torch, gliner_class = fake_modules(model)
    service = gliner_service.load(import_module)
    assert gliner_class.loads == [
        ("urchade/gliner_multi-v2.1", {"local_files_only": True, "map_location": "cuda:0"})
    ]
    assert sorted(imported) == ["gliner", "torch"]
    assert service.torch is torch
    assert service.parameters == model.parameters
    assert set(service.routes) == {"/predict"}


def test_check_reports_versions_without_loading(model):
    import_module, imported, _, gliner_class = fake_modules(model)
    assert gliner_service.check(import_module) == {
        "torch": "2.11.0+cu128",
        "gliner": "0.2.30",
        "cuda_available": True,
    }
    assert sorted(imported) == ["gliner", "torch"]
    assert gliner_class.loads == []


# V8


def test_valid_request_calls_the_model_and_returns_five_fields(service, model):
    route = service.routes["/predict"]
    args = route.prepare({"text": "hub talked to Alice", "labels": ["host", "person"], "threshold": 0.3})
    answer = route.call(args)
    assert model.calls == [{"text": "hub talked to Alice", "labels": ["host", "person"], "threshold": 0.3}]
    assert answer == {
        "entities": [
            {"start": 0, "end": 3, "text": "hub", "label": "host", "score": 0.91},
            {"start": 11, "end": 16, "text": "Alice", "label": "person", "score": 0.6},
        ]
    }
    first = answer["entities"][0]
    assert type(first["start"]) is int and type(first["end"]) is int
    assert type(first["score"]) is float
    json.dumps(answer)


def test_threshold_defaults_to_one_half(service, model):
    route = service.routes["/predict"]
    route.call(route.prepare({"text": "hub", "labels": ["host"]}))
    assert model.calls[0]["threshold"] == 0.5
    assert gliner_service.DEFAULT_THRESHOLD == 0.5


@pytest.mark.parametrize("threshold", [1, 1.0, 0.0001])
def test_threshold_up_to_and_including_1_is_accepted(service, model, threshold):
    route = service.routes["/predict"]
    route.call(route.prepare({"text": "hub", "labels": ["host"], "threshold": threshold}))
    assert model.calls[0]["threshold"] == threshold


def test_25_labels_are_accepted(service, model):
    labels = [f"label{n}" for n in range(25)]
    route = service.routes["/predict"]
    route.call(route.prepare({"text": "hub", "labels": labels}))
    assert model.calls[0]["labels"] == labels


def test_predict_over_http(model):
    import_module, _, torch, _ = fake_modules(model)
    service = gliner_service.load(import_module)
    httpd = server.make_server(0, service.routes, torch, 2)
    handlers = {}
    thread = threading.Thread(
        target=server.serve, args=(httpd, lambda signum, handler: handlers.setdefault(signum, handler))
    )
    thread.start()
    try:
        connection = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=5)
        connection.request("POST", "/predict", json.dumps({"text": "hub talked to Alice", "labels": ["host"]}))
        response = connection.getresponse()
        assert response.status == 200
        assert json.loads(response.read())["entities"][0] == {
            "start": 0, "end": 3, "text": "hub", "label": "host", "score": 0.91
        }
        connection.close()
        connection = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=5)
        connection.request("POST", "/predict", json.dumps({"text": "", "labels": ["host"]}))
        response = connection.getresponse()
        assert response.status == 400
        assert "text" in json.loads(response.read())["error"]
        connection.close()
    finally:
        handlers[signal.SIGTERM](signal.SIGTERM, None)
        thread.join(10)
    assert not thread.is_alive()


# V9


@pytest.mark.parametrize(
    "body,field",
    [
        ({"labels": ["host"]}, "text"),
        ({"text": "", "labels": ["host"]}, "text"),
        ({"text": 5, "labels": ["host"]}, "text"),
        ({"text": ["hub"], "labels": ["host"]}, "text"),
        ({"text": "hub"}, "labels"),
        ({"text": "hub", "labels": []}, "labels"),
        ({"text": "hub", "labels": "host"}, "labels"),
        ({"text": "hub", "labels": [f"l{n}" for n in range(26)]}, "labels"),
        ({"text": "hub", "labels": ["host", "host"]}, "labels"),
        ({"text": "hub", "labels": ["host", ""]}, "labels"),
        ({"text": "hub", "labels": ["host", 3]}, "labels"),
        ({"text": "hub", "labels": ["host"], "threshold": 0}, "threshold"),
        ({"text": "hub", "labels": ["host"], "threshold": 1.01}, "threshold"),
        ({"text": "hub", "labels": ["host"], "threshold": -0.5}, "threshold"),
        ({"text": "hub", "labels": ["host"], "threshold": "0.5"}, "threshold"),
        ({"text": "hub", "labels": ["host"], "threshold": True}, "threshold"),
        ({"text": "hub", "labels": ["host"], "threshold": None}, "threshold"),
        ({"text": "hub", "labels": ["host"], "threshold": float("nan")}, "threshold"),
    ],
)
def test_bad_field_is_400_naming_it_and_the_model_is_not_called(service, model, body, field):
    error = refused(service.routes["/predict"], body)
    assert error.status == 400
    assert error.body["error"].startswith(field + " ")
    assert set(error.body) == {"error"}
    assert model.calls == []
    assert model.split_texts == []


def test_bad_field_messages(service):
    route = service.routes["/predict"]
    assert refused(route, {"text": ""}).body == {"error": "text must be a non-empty string"}
    assert refused(route, {"text": "a", "labels": []}).body == {
        "error": "labels must be a list of 1 to 25 non-empty strings"
    }
    assert refused(route, {"text": "a", "labels": ["x", "x"]}).body == {
        "error": "labels must be distinct"
    }
    assert refused(route, {"text": "a", "labels": ["x"], "threshold": 2}).body == {
        "error": "threshold must be a number above 0 and at most 1"
    }


# V10


def test_text_over_the_model_limit_is_422_and_the_model_is_not_called(service, model):
    text = " ".join(["word"] * 385)
    error = refused(service.routes["/predict"], {"text": text, "labels": ["host"]})
    assert error.status == 422
    assert error.body == {
        "error": "text has 385 words; the model reads at most 384",
        "words": 385,
        "limit": 384,
    }
    assert model.split_texts == [text]
    assert model.calls == []


def test_text_at_the_model_limit_is_accepted(service, model):
    text = " ".join(["word"] * 384)
    route = service.routes["/predict"]
    route.call(route.prepare({"text": text, "labels": ["host"]}))
    assert model.calls[0]["text"] == text


def test_word_limit_is_read_from_the_model(model):
    model.config.max_len = 3
    import_module, _, _, _ = fake_modules(model)
    route = gliner_service.load(import_module).routes["/predict"]
    error = refused(route, {"text": "a b c d", "labels": ["host"]})
    assert (error.status, error.body["words"], error.body["limit"]) == (422, 4, 3)
    route.call(route.prepare({"text": "a b c", "labels": ["host"]}))
    assert len(model.calls) == 1
