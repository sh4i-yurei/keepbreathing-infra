"""The MiniCheck service: whether a document supports a claim, through POST /score.

MiniCheck's own loader asks transformers for device_map="auto", which puts
layers on the CPU when the card is busy at that moment. While the service builds
MiniCheck, and only then, a stand-in replaces that loader and sends every layer
to the card, so the model either loads whole onto the card or fails.
"""

from functools import partial

from workstation.wms_services.server import RequestError, Route, Service

MODEL_NAME = "flan-t5-large"
DEVICE_MAP = {"": "cuda:0"}
MAX_PAIRS = 16


class _OnCard:
    """Stands in for AutoModelForSeq2SeqLM and loads the whole model onto cuda:0."""

    def __init__(self, real):
        self.real = real

    def from_pretrained(self, *args, **kwargs):
        kwargs.pop("device_map", None)
        return self.real.from_pretrained(*args, device_map=dict(DEVICE_MAP), **kwargs)


def check(import_module):
    """Import the libraries and report their versions, without building MiniCheck."""
    torch = import_module("torch")
    nltk = import_module("nltk")
    import_module("minicheck.minicheck")
    return {
        "torch": torch.__version__,
        "nltk": nltk.__version__,
        "cuda_available": torch.cuda.is_available(),
    }


def load(import_module):
    """Build MiniCheck with its loader sent to the card, and return the service."""
    torch = import_module("torch")
    inference = import_module("minicheck.inference")
    minicheck = import_module("minicheck.minicheck")
    original = inference.AutoModelForSeq2SeqLM
    inference.AutoModelForSeq2SeqLM = _OnCard(original)
    try:
        mc = minicheck.MiniCheck(model_name=MODEL_NAME, cache_dir=None)
    finally:
        inference.AutoModelForSeq2SeqLM = original
    routes = {"/score": Route(prepare, partial(score, mc))}
    return Service(torch, routes, mc.model.model.parameters)


def _strings(body, field):
    value = body.get(field)
    if not (
        isinstance(value, list)
        and 1 <= len(value) <= MAX_PAIRS
        and all(isinstance(item, str) and item != "" for item in value)
    ):
        raise RequestError(400, f"{field} must be a list of 1 to {MAX_PAIRS} non-empty strings")
    return value


def prepare(body):
    """Check a /score body and return its documents and claims, or raise RequestError."""
    docs = _strings(body, "docs")
    claims = _strings(body, "claims")
    if len(docs) != len(claims):
        raise RequestError(400, "docs and claims must have the same length")
    return docs, claims


def score(mc, args):
    """Score each pair and return its label and support probability, in order."""
    docs, claims = args
    labels, probabilities, _, _ = mc.score(docs=docs, claims=claims)
    return {
        "results": [
            {"label": int(label), "support_prob": float(probability)}
            for label, probability in zip(labels, probabilities, strict=True)
        ]
    }
