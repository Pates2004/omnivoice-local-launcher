# OmniVoice Local Launcher

One-click Windows installer and launcher for the
[OmniVoice](https://github.com/k2-fsa/OmniVoice) Gradio web interface.

## Quick start

Run:

```bat
start.bat
```

The same entry point detects the hardware, installs the matching PyTorch
runtime, validates it with a real tensor operation, and starts the web UI at
`http://127.0.0.1:7860`.
The browser opens only after that server is ready, including when a first model
download takes several minutes. `-NoBrowser` disables automatic opening.

Auto chooses the only eligible GPU, asks which one to use if several are
eligible, or uses CPU if none qualify. No vendor has priority. Only the selected
PyTorch build is installed. Recognized older NVIDIA cards use CUDA 12.6; newer
compatible cards use CUDA 12.8. ROCm uses the PyTorch `torch.cuda` API.
The launcher validates the selected device with a tensor and attention test.

## First launch and isolation

The launcher detects compatible x64 Python installations and offers:

1. portable Python 3.12.10 in `env/` (recommended);
2. a local `venv/` based on system Python.

Both choices are isolated inside this checkout; system Python packages are not
modified. The selected Python mode is remembered in `.launcher/`.

After moving to another PC or changing the GPU, use `start.bat -Backend Auto`
to clear a previously forced backend and prepare the runtime for current hardware.
Do not copy installed Python environments between computers. This web launcher
does not manage OmniSonic settings/presets, so Power Switch belongs to OmniSonic only.

Portable mode downloads the official [CPython NuGet package](https://www.nuget.org/packages/python/3.12.10)
and verifies SHA-256; it does not register Python globally or change system PATH.
This replaces the embedded ZIP, whose isolation broke pip builds of ROCm's source
package with `Cannot import 'setuptools.build_meta'`. After updating the launcher,
retry `start.bat -Mode Portable`; deleting the application or installing a global
HIP SDK is not needed to resolve that Python build error.

The launcher isolates inherited Python path/startup settings for child processes
while preserving pip proxy, certificate, index and security policies. Pip options
that redirect installation or choose another interpreter are rejected explicitly,
not treated as a GPU failure. If pip requires a virtual environment, choose
`-Mode System` with a compatible installed Python or consult the person responsible
for that policy. Standalone portable Python is not a venv; this requirement is
never disabled silently.

After activation or relocation, generated Python wrappers such as `pip.exe` and
ROCm's `offload-arch.exe` are repaired before accelerator validation. Their
installation records are updated; native tools and base Python are not rewritten.
The successful check is remembered for the runtime path and helper version, so
unchanged starts do not rescan every installed file. This does not make a system
venv portable between computers: it still depends on its base Python. Editable
package hooks can also refer to the old source folder after moving the project;
use `start.bat`, not arbitrary installed console commands from another directory.

Po polsku: launcher izoluje ścieżki Pythona, ale zachowuje zasady sieciowe i
bezpieczeństwa pip. Gdy konfiguracja pip wskazuje innego Pythona lub katalog
instalacji, pokazuje błąd zamiast przebudowywać GPU. Jeśli pip wymaga venv, wybierz
`-Mode System` ze zgodnym Pythonem albo uzgodnij zmianę tej zasady; portable nie
jest venv. Po przeniesieniu środowiska naprawiane są rozpoznane pliki uruchamiające
pakiety, w tym `pip.exe` i `offload-arch.exe`, bez zmieniania systemowego Pythona.
Zapamiętanie wyniku pozwala pominąć pełne skanowanie przy kolejnym zwykłym starcie.
Nie czyni to dowolnego venv przenośnym między komputerami: nadal potrzebuje on
bazowego Pythona, a instalacja edytowalna może wskazywać dawne źródła. Uruchamiaj
program przez `start.bat`, nie przez dowolne narzędzie z katalogu Scripts.

On normal startup the launcher checks hardware, declared dependency versions,
and a real accelerator operation. Full application imports and `pip check` run
during installation, with `-InstallOnly`, or after installer inputs/hardware change.
An outdated marker is refreshed if the existing runtime passes validation, without
rebuilding a working environment. Application and model loading still take time.

Read-only Python discovery has a 10-second deadline per candidate; runtime
checks have a 300-second deadline. Adjust them with `-DiscoveryTimeoutSeconds`
and `-ProbeTimeoutSeconds` when needed. A timed-out check stops only its owned
process tree, reports its phase and diagnostic logs, and does not automatically
reinstall packages or silently switch to CPU. These deadlines do not interrupt
package installation, downloads, or actual speech generation.

Po polsku: wykrywanie Pythona ma limit 10 sekund na kandydata, a kontrole
środowiska 300 sekund. Opcje `-DiscoveryTimeoutSeconds` i `-ProbeTimeoutSeconds`
pozwalają je zmienić. Przekroczenie limitu kończy tylko procesy danej kontroli,
z podaniem etapu i logów. Nie uruchamia automatycznie reinstalacji ani CPU.
Limity nie dotyczą pobierania, instalacji pakietów ani generowania mowy.

AMD ROCm is a supported profile, subject to the GPU/Windows/driver requirements
in the backend matrix. The required ROCm SDK Python packages are installed inside
the selected environment. A compatible AMD graphics driver is still required;
see [AMD's Windows guide](https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/install/installryz/windows/install-pytorch.html).

Installation is transactional. A replacement is built and tested in
`env.new/` or `venv.new/`; only a fully valid runtime replaces the active
environment. The previous working environment is kept as `env.old/` or
`venv.old/`.
An already existing `.old` backup is temporarily moved to a unique
`.retained-*` sibling, not erased before final-path validation. Failed activation
restores the original active runtime and its original backup whenever files are
not in use. Recovery obstacles report the exact retained locations; a cleanup
failure after successful validation is a warning, not a false installation failure.
These managed runtime backups are ignored by Git.

Po polsku: zastana kopia `.old` nie jest kasowana przed sprawdzeniem nowego
środowiska w docelowym miejscu. Na czas zamiany trafia do `.retained-*`.
Nieudana aktywacja przywraca wcześniejsze środowisko i jego kopię, o ile pliki
nie są używane. Przy przeszkodzie launcher podaje zachowane ścieżki odzyskiwania.
An orphan `.old` left by an interrupted activation remains available for recovery.
A failed interpreter probe also permits repair/discovery of a replacement Python;
native stderr diagnostics do not unexpectedly abort the probe.
A per-project lock prevents another launcher from validating or replacing that
runtime while installation or the web server is running. Close the existing
server before starting another launcher for the same checkout.

The bundled engine rejects malformed voice presets before inference and validates
decoded audio before postprocessing, so invalid token indices or NaN/infinite
samples cannot silently become an apparently successful result.

Python/backend preferences are saved only after a successful operation; failed
repair retains the saved working choice. Paths containing spaces, exclamation
marks and shell metacharacters are covered by batch-launch regression tests.

## Voice cloning and ASR

The Voice Clone preprocessing checkbox is applied while preparing the reference
prompt, and reference/ASR errors are reported in the operation's status field.
Clone and design requests share one model queue, including requests from different
browser tabs. Whisper supports references longer than 30 seconds. Short, clean
references (3-10 seconds) are still recommended for voice cloning.

Empty/non-finite reference waveforms, invalid sample rates and clips shorter than
one tokenizer frame are rejected before synthesis. Array/tensor references are
converted to float32 mono before resampling/tokenization, including float64
arrays and bfloat16 tensors.

`--no-asr` in the Python demo skips Whisper preloading, not on-demand transcription:
leaving the reference transcript blank still loads Whisper when needed.

## Backend selection

Normal users can leave automatic detection enabled. Manual overrides are
available for diagnostics and multi-GPU systems:

```bat
start.bat -Backend Auto
start.bat -Backend CUDA
start.bat -Backend ROCm
start.bat -Backend XPU
start.bat -Backend CPU
```

The environment variable `OMNIVOICE_BACKEND` accepts the same values.
`-Backend` wins over this variable. Both apply to the current launch only;
previously saved backend choices no longer override Auto. If validation fails,
you can retry, select another GPU, use CPU for this launch, or cancel. Another
device supported by the same PyTorch build can be tried without reinstalling.
An unreadable Windows inventory does not trigger any installation. Entering
`0` or leaving the choice empty cancels the device or Python setup menu.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\launcher.ps1 -HardwareOnly
```

`-HardwareOnly` lists the devices and drivers without changing any settings or
installing a runtime. If the names from Windows and PyTorch cannot be matched
unambiguously, normal startup asks for the device PyTorch should actually use.

Backend package versions and supported-hardware patterns live in
`installer_backends.json`. PyTorch is installed before the application and
is intentionally not selected by `pyproject.toml`.

Python mode can be changed with:

```bat
start.bat -Mode Portable
start.bat -Mode System
```

## Other options

```bat
start.bat -NoBrowser
start.bat -InstallOnly
start.bat -BootstrapOnly
start.bat -SelfTest
```

- `-NoBrowser` keeps the automatic browser opener disabled.
- `-InstallOnly` installs and validates the complete runtime without starting
  Gradio.
- `-BootstrapOnly` validates or creates only the selected Python environment.
- `-SelfTest` checks installer structure and simulated CUDA, ROCm, XPU, CPU,
  unsupported-device, Windows-version, override, and marker scenarios.

## Requirements

- Windows 10 or newer with Windows PowerShell 5.1;
- Windows 11 for the native AMD ROCm and Intel XPU profiles;
- internet access for the first installation and model download;
- a GPU supported by the selected vendor runtime, or CPU fallback.

The web launcher uses Gradio. wxPython belongs to the separate OmniSonic
desktop application and is not installed here.

Playback happens in the browser, not in the Python launcher. For virtual cables
or separate speakers, choose the browser's output in Windows Volume Mixer
(or its own output controls if available). This affects the browser audio
session; it does not change the launcher's model or microphone.

Checkpoints with a bundled `audio_tokenizer/` still use it. If that directory
is absent, the bundled engine now uses the official
[`bosonai/higgs-audio-v2-tokenizer`](https://huggingface.co/bosonai/higgs-audio-v2-tokenizer),
matching OmniVoice upstream.

The bundled engine's opt-in `generate(normalize_text=True, language="pl")`
supports lightweight standalone-integer normalization through `num2words`,
including Polish and English. Basic conversion preserves compound numeric forms
and inline voice/pronunciation tags; it is not a full grammar-aware normalizer.
Unsupported languages or missing converters now report an error instead of
silently leaving numbers unchanged. Optional richer WeText normalization for
English/Chinese is retained when its native dependencies are already available;
the launcher does not automatically install that native stack on Windows.
For the Python API, omitted language retains the upstream English/Chinese
heuristic: supply an explicit language for other input text.

## Launcher regression tests

Run `powershell -File tests/test_launcher.ps1` for startup logic tests. Add
`-Portable` to download portable Python, build the small ROCm source package,
and verify pip after environment activation/renaming. No GPU or global HIP SDK
is needed for that package-build test. Disposable fixtures go to
`D:\work\Trash\<checkout-directory-name>`; useful diagnostics belong to
`D:\work\Workspace\<checkout-directory-name>`. C: is used only when D: does not
exist. Access errors remain visible. Linux test fixtures use the system temporary
directory. The application runtime and user data remain beside the launcher.

`tests/test_demo_reference.py` checks web clone options, errors, PCM clipping and
long-reference transcription without loading model weights. For an optional
real-device regression using cached OmniVoice/Whisper models:

```powershell
. .\project_materials.ps1
$testOutput = Join-ProjectMaterialPath (Get-Location).Path 'Workspace\web-smoke'
env\python.exe -B tests/smoke_web_inference.py --backend rocm --reference long-test.wav --output $testOutput
```

Use a reference longer than 30 seconds and a new output directory for each run.
With system-Python mode use `venv\Scripts\python.exe` instead. The test checks the
actual web callbacks for cloning/design and verifies their shared GPU queue.
The test checks on-demand ASR for the synthetic reference; it does not accept
a separate transcript argument.

## Credits

- Launcher wrapper: Pates2004.
- TTS engine: Han Zhu and the
  [k2-fsa OmniVoice contributors](https://github.com/k2-fsa/OmniVoice).

Licensed under Apache-2.0. See [LICENSE](LICENSE).
