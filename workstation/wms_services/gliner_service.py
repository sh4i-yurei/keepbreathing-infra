"""The GLiNER service: named entities from text, through POST /predict.

The model loads from the pinned snapshot onto the card. Every request is checked
before the model sees it, and a text longer than the model reads is refused,
because GLiNER would otherwise cut it and answer only for the start.
"""

from functools import partial

from workstation.wms_services.server import RequestError, Route, Service

MODEL = "urchade/gliner_multi-v2.1"
DEVICE = "cuda:0"
MAX_LABELS = 25
DEFAULT_THRESHOLD = 0.5


def check(import_module):
    """Import the libraries and report their versions, without loading the model."""
    torch = import_module("torch")
    gliner = import_module("gliner")
    return {
        "torch": torch.__version__,
        "gliner": gliner.__version__,
        "cuda_available": torch.cuda.is_available(),
    }


def load(import_module):
    """Load the model onto the card and return the service that serves it."""
    torch = import_module("torch")
    gliner = import_module("gliner")
    model = gliner.GLiNER.from_pretrained(MODEL, local_files_only=True, map_location=DEVICE)
    routes = {"/predict": Route(partial(prepare, model), partial(predict, model))}
    return Service(torch, routes, model.parameters)


def _is_text(value):
    return isinstance(value, str) and value != ""


def prepare(model, body):
    """Check a /predict body and return the model's arguments, or raise RequestError."""
    text = body.get("text")
    if not _is_text(text):
        raise RequestError(400, "text must be a non-empty string")
    labels = body.get("labels")
    if not (
        isinstance(labels, list)
        and 1 <= len(labels) <= MAX_LABELS
        and all(_is_text(label) for label in labels)
    ):
        raise RequestError(400, f"labels must be a list of 1 to {MAX_LABELS} non-empty strings")
    if len(set(labels)) != len(labels):
        raise RequestError(400, "labels must be distinct")
    threshold = body.get("threshold", DEFAULT_THRESHOLD)
    if (
        isinstance(threshold, bool)
        or not isinstance(threshold, (int, float))
        or not 0 < threshold <= 1
    ):
        raise RequestError(400, "threshold must be a number above 0 and at most 1")
    words = sum(1 for _ in model.data_processor.words_splitter(text))
    limit = model.config.max_len
    if words > limit:
        raise RequestError(
            422, f"text has {words} words; the model reads at most {limit}", words=words, limit=limit
        )
    return text, labels, threshold


def predict(model, args):
    """Run the model and return its entities, five fields each, in its order."""
    text, labels, threshold = args
    entities = model.predict_entities(text, labels, threshold=threshold)
    return {
        "entities": [
            {
                "start": int(entity["start"]),
                "end": int(entity["end"]),
                "text": entity["text"],
                "label": entity["label"],
                "score": float(entity["score"]),
            }
            for entity in entities
        ]
    }
