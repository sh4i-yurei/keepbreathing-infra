# Workstation model service

`install.ps1` installs llama-swap as the `wms-llama-swap` WinSW service. It serves the `embed`, `embed-bulk`, `rerank`, and `gen` llama.cpp roles and the `gliner` and `minicheck` Python services only on `127.0.0.1:8410`. The pinned downloads, model hashes, and role settings are in `config.psd1`.

The `processor` group keeps `embed` loaded on the processor. The `card` group contains `embed-bulk`, `rerank`, `gen`, `gliner` and `minicheck`; they take turns on the card. A request for another model waits until the running answer ends. A card model that does not fit alongside other programs returns an error to its caller instead of running slowly on the processor. The card roles unload after 30 idle minutes; `embed` stays loaded.

Run from an elevated PowerShell 7 session on the workstation:

```powershell
./install.ps1
```

The installer verifies every pinned file before changing the live service. It leaves a mismatching cached file in place for inspection and deletes a mismatching fresh download. A complete second run reports `No changes required.` The manifest under the destination records the last llama.cpp build that served an embedding request. A pin change stages and validates the new build, then swaps folders while the service is stopped. After a llama.cpp or live configuration change, the installer asks every model and both Python services to answer. If a check fails, the installer restores the recorded configuration and build and reports the failure.

After a failed pin change, the manifest remains `partial`; the next run retries the requested pin change. A failed first install has no recorded served build, so its unverified folders are discarded after stopping the service and the new build is staged and checked again.

The default program destination is `C:\ProgramData\keepbreathing\model-service`; model files and downloads are under `D:\model-service\models` and `D:\model-service\dl`. Use `-DestinationRoot`, `-ModelRoot`, and `-CacheRoot` to override them. `./install.ps1 -Uninstall` removes only the service and program destination, retaining the models, the cache, and the Python services' folders described below.

## Python services

Two Python services run behind the same llama-swap as the llama.cpp roles. `gliner` finds named entities in a text, and `minicheck` checks whether a document supports a claim. llama-swap starts each one on its first request and stops it after 30 idle minutes, as it does the other card roles. Callers reach them through llama-swap's `/upstream/<name>/` prefix, which passes the request on with the prefix removed.

GLiNER takes a text, 1 to 25 distinct labels, and an optional threshold between 0 and 1 that defaults to 0.5:

```bash
curl -s https://wsopticon1.tail4cf2f3.ts.net/upstream/gliner/predict \
  -H 'Content-Type: application/json' \
  -d '{"text": "Ada Lovelace worked with Charles Babbage in London.", "labels": ["person", "city"], "threshold": 0.5}'
```

It answers with `{"entities": [...]}`, where each entity has `start`, `end`, `text`, `label` and `score`, in the order GLiNER found them.

MiniCheck takes two lists of the same length, 1 to 16 documents and the claims to check against them, and scores each pair in order:

```bash
curl -s https://wsopticon1.tail4cf2f3.ts.net/upstream/minicheck/score \
  -H 'Content-Type: application/json' \
  -d '{"docs": ["The meeting moved from Tuesday to Thursday."], "claims": ["The meeting is on Thursday."]}'
```

It answers with `{"results": [{"label": 1, "support_prob": ...}]}`, one result per pair. A label of 1 means the document supports the claim. MiniCheck splits a long document into chunks itself, so documents have no length limit.

A malformed request gets 400 with the field named. Two other answers need handling by the caller:

- **422 from GLiNER** means the text is longer than the model reads. The model reads at most 384 words and silently drops the rest, so the service refuses a longer text instead of returning entities from only its start. The answer is `{"error": ..., "words": <n>, "limit": <max>}`; split the text and send the parts.
- **503 with `Retry-After: 5`** from either service means the card ran out of memory during the call. Wait the given seconds and send the request again, as for llama-swap's 429 when the card is full.

The installer puts a pinned Python 3.12 at `bin\python\current\python.exe` under the program destination. Each service has its own locked package environment under `D:\model-service\py` (`-PyRoot`). The folder is named after the service and a hash of its lock file and the Python build, so a changed lock or a new Python is built in a new folder beside the old one, and the old one is removed only after the new one has served. The model files are under `D:\model-service\hf` (`-HfRoot`) in the Hugging Face cache layout, and NLTK's tokenizer data is under `D:\model-service\nltk` (`-NltkRoot`). The services load only these pinned files and never reach the network while they run. Hub kernels are turned off, because transformers would otherwise fetch compiled kernels from the Hugging Face Hub when a model is on the card. A transformers version change in either lock must be followed by an installer run on the card, because only the service check after start can show that transformers still honours this switch. Every installer run checks the hash of each pinned file again, about 5 GB in all, which takes from a few seconds to a minute.

The Python services need the same NVIDIA setting as llama.cpp, for the same reason. Under Manage 3D settings, Program Settings, the program `C:\ProgramData\keepbreathing\model-service\bin\python\current\python.exe` has CUDA - Sysmem Fallback Policy set to Prefer No Sysmem Fallback. The path stays the same when the Python pin changes, because the setting is kept per path. It has not been shown that the setting survives a pin change that replaces that file, so after every Python pin change, apply the setting to that program again.

## Publishing on the tailnet

`config.psd1` has `Publish = @{ Enabled = $true; HttpsPort = 443; Paths = @{ '/bulk/v1/models' = '/v1/models'; '/bulk/v1/embeddings' = '/upstream/embed-bulk/v1/embeddings' } }`. The installer keeps llama-swap bound to localhost and uses node-level Tailscale Serve to make it available at `https://wsopticon1.tail4cf2f3.ts.net`. Publishing was switched on only after the grant in `tailscale/policy.hujson` that restricts port 443 on the workstation to the intended devices had been applied and confirmed live. If that grant is ever removed or widened, turn publishing off first.

The same address has a second base, `https://wsopticon1.tail4cf2f3.ts.net/bulk`, for Lumen's index passes. It takes its two paths from `Publish.Paths`: `/bulk/v1/models` is llama-swap's own model list, which needs no model, and `/bulk/v1/embeddings` goes to `embed-bulk` on the card. Both fill the same index that searches through the main address read, because each list holds a model named `embed`.

Lumen's background refresh uses `/bulk`. Until that refresh is live, `/bulk` is also Lumen's configured address, so searches and updates run on the card. Once it is live, the configured address goes back to the main one, which embeds on the processor. The searches must be back on the processor before Bonsai goes live. The list at `/bulk` answers even when `embed-bulk` can't load because something else holds the card, so Lumen then reports the error with its first batch.

An older version of the installer refuses a port that has more than one path. So before going back to one, and after a path in `Publish.Paths` was renamed or removed, run `tailscale serve --yes --https=443 off` and then the installer.

To stop publishing, set `Publish.Enabled = $false` and run `./install.ps1` again. The installer removes a port mapping only when every handler on the port is one of its own. If a status read fails after a change, the installer reports the unconfirmed result. Inspect `tailscale serve status --json`; if the installer refuses the port or cannot confirm removal, remove the mapping manually with `tailscale serve --yes --https=443 off` after checking what occupies that port. Never use `tailscale serve reset` on this machine: it removes every Serve mapping on the node.

After a pin change, check that `wms-llama-swap` is running and send a request to the `embed` role through `http://127.0.0.1:8410/v1/embeddings`. The installer itself makes that request for a new llama.cpp build. The owner's Windows checks also verify the NVIDIA profile and service behavior after restart; those checks are outside the local Pester suite.

The service relies on one NVIDIA Control Panel setting, because without it the driver silently spills a model that does not fit into system memory and generation slows sharply. Under Manage 3D settings, Program Settings, the program `C:\ProgramData\keepbreathing\model-service\bin\llama.cpp\current\llama-server.exe` has CUDA - Sysmem Fallback Policy set to Prefer No Sysmem Fallback. It has not been shown that the setting survives a pin change that replaces that file, so after every llama.cpp pin change, open the panel and apply the setting to that program again before relying on the service.
