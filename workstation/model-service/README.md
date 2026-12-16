# Workstation model service

`install.ps1` installs llama-swap as the `wms-llama-swap` WinSW service. It serves the `embed`, `rerank`, and `gen` roles only on `127.0.0.1:8410`. The pinned downloads, model hashes, and role settings are in `config.psd1`.

Run from an elevated PowerShell 7 session on the workstation:

```powershell
./install.ps1
```

The installer verifies every pinned file before changing the live service. It leaves a mismatching cached file in place for inspection and deletes a mismatching fresh download. A complete second run reports `No changes required.` The manifest under the destination records the last llama.cpp build that served an embedding request. A pin change stages and validates the new build, then swaps folders while the service is stopped. If the new build fails to serve, the installer restores the recorded build and reports the failure.

After a failed pin change, the manifest remains `partial`; the next run retries the requested pin change. A failed first install has no recorded served build, so its unverified folders are discarded after stopping the service and the new build is staged and checked again.

The default program destination is `C:\ProgramData\keepbreathing\model-service`; model files and downloads are under `D:\model-service\models` and `D:\model-service\dl`. Use `-DestinationRoot`, `-ModelRoot`, and `-CacheRoot` to override them. `./install.ps1 -Uninstall` removes only the service and program destination, retaining the models and cache.

## Publishing on the tailnet

`config.psd1` has `Publish = @{ Enabled = $true; HttpsPort = 443 }`. The installer keeps llama-swap bound to localhost and uses node-level Tailscale Serve to make it available at `https://wsopticon1.tail4cf2f3.ts.net`. Publishing was switched on only after the grant in `tailscale/policy.hujson` that restricts port 443 on the workstation to the intended devices had been applied and confirmed live. If that grant is ever removed or widened, turn publishing off first.

To stop publishing, set `Publish.Enabled = $false` and run `./install.ps1` again. The installer removes a port mapping only when the live Serve status shows exactly its own single proxy handler. If a status read fails after a change, the installer reports the unconfirmed result. Inspect `tailscale serve status --json`; if the installer refuses the port or cannot confirm removal, remove the mapping manually with `tailscale serve --yes --https=443 off` after checking what occupies that port. Never use `tailscale serve reset` on this machine: it removes every Serve mapping on the node.

After a pin change, check that `wms-llama-swap` is running and send a request to the `embed` role through `http://127.0.0.1:8410/v1/embeddings`. The installer itself makes that request for a new llama.cpp build. The owner's Windows checks also verify the NVIDIA profile and service behavior after restart; those checks are outside the local Pester suite.

The service relies on one NVIDIA Control Panel setting, because without it the driver silently spills a model that does not fit into system memory and generation slows sharply. Under Manage 3D settings, Program Settings, the program `C:\ProgramData\keepbreathing\model-service\bin\llama.cpp\current\llama-server.exe` has CUDA - Sysmem Fallback Policy set to Prefer No Sysmem Fallback. It has not been shown that the setting survives a pin change that replaces that file, so after every llama.cpp pin change, open the panel and apply the setting to that program again before relying on the service.
