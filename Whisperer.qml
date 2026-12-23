import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Common
import qs.DCommon.Widgets
import qs.Services
import qs.Modules.Plugins

PluginComponent {
    id: root

    readonly property string whispererId: "whisperer"
    // Unique per-widget instance so Proc.runCommand IDs don't collide when the
    // plugin is loaded once per output (e.g. multi-monitor setups in Niri/Hyprland).
    readonly property string instanceId: Math.random().toString(36).substring(2, 9)
    readonly property string home: Quickshell.env("HOME")
    // mktemp creates a private directory per take under the user's runtime dir.
    property string sessionDir: ""
    property int startGeneration: 0
    property bool shuttingDown: false
    readonly property string recordingPath: sessionDir + "/recording.wav"
    // Records which media players we paused (duck fallback) so we resume only those
    readonly property string duckMarkerPath: sessionDir + "/ducked"
    readonly property int maxRecordSeconds: 300
    // whisper-cli CPU threads (-t). User-configurable in settings, capped there
    // to the machine's thread count; 0/unset falls back to 4.
    property int transcribeThreads: 4
    // Peak level below this is treated as silence and never sent to whisper,
    // avoiding hallucinated transcripts ("Thank you." etc.) being typed
    readonly property real silenceThresholdDb: -40
    // |sample| ceiling for s16 (signed 16-bit) audio, for dBFS conversion
    readonly property int s16PeakMax: 32768

    // idle | preparing | recording | stopping | transcribing | polishing | aiError | error
    property string sttState: "idle"
    property int elapsedSeconds: 0
    property string pendingText: ""
    property var history: []
    // Whether the current recording is transcribed by an AI model (audio sent
    // to OpenRouter) instead of local whisper
    property bool aiSession: false

    // Settings (persisted via PluginService)
    // Local transcription backend: "whisper.cpp" (bundled model files) or
    // "faster-whisper" (whisper-ctranslate2 CLI). Only backends actually
    // installed are offered in settings; this may still hold an uninstalled
    // value if the tool was removed after selection.
    property string backend: "whisper.cpp"
    property string whisperBin: home + "/.local/bin/whisper-cli"
    property string modelPath: home + "/.local/share/whisperer/models/ggml-base.en.bin"
    // Offload whisper.cpp inference to the GPU (Vulkan/CUDA) when the binary was
    // built with GPU support. Off by default: it only helps with a capable
    // discrete GPU — integrated GPUs are typically slower than the CPU path.
    // When off we pass --no-gpu so a GPU-enabled build stays deterministic.
    property bool whisperUseGpu: false
    // Model size name for faster-whisper. Settings downloads it into a managed
    // directory (fwModelsDir/<name>) which we pass via --model_directory;
    // preflight requires it to be present before recording is allowed.
    property string ctModel: "base.en"
    readonly property string fwModelsDir: home + "/.local/share/whisperer/faster-whisper"
    // Base URL of a running whisper-server (whisper.cpp's HTTP server) for the
    // "whisper-server" backend. The server keeps the model loaded between
    // dictations, so each request skips the per-run model-load cost. Threads
    // and GPU are fixed at server startup; the model is hot-swapped from the
    // settings model manager (POST /load), and each request carries only the
    // per-utterance options (language, translate, prompt).
    property string serverUrl: "http://127.0.0.1:8910"
    property string language: "en"
    property bool translateToEnglish: false
    property bool typeText: true
    property bool copyText: true
    property bool soundCues: true
    property var customWords: []
    property var snippets: []
    property string aiProvider: "openrouter"   // "openrouter" | "google"
    property string aiApiKey: ""               // OpenRouter key
    property string aiModel: "google/gemini-3.5-flash"
    property string googleApiKey: ""           // Google AI Studio (Gemini API) key
    property string googleModel: "gemini-2.5-flash"
    property string aiStyle: ""
    property string overlayPosition: "bottom"  // "bottom" | "top"
    property bool autoStopEnabled: false
    property int autoStopSeconds: 3
    // Remove speaker audio (music) from the recording. When PipeWire echo
    // cancellation is available it captures a cleaned virtual mic; otherwise it
    // falls back to pausing media players while recording (see aecTier below).
    property bool cancelBackgroundMusic: false

    // Background-music handling, chosen by capability (see detectAudioCleanup):
    //   "aec"  – PipeWire echo-cancel virtual source available (preferred)
    //   "duck" – no AEC, but playerctl present, so pause media while recording
    //   "none" – feature unavailable; record the raw mic exactly as before
    property string aecTier: "none"
    // The echo-cancel virtual source is confirmed present and ready to record from
    property bool aecReady: false
    // Named virtual source exposed by the echo-cancel module
    readonly property string aecSourceName: "whisperer-aec"
    // True only when we should actually capture through the cleaned source. Any
    // failure to load/confirm it leaves this false, so recording falls back to
    // the default mic — never worse than before the feature existed.
    readonly property bool aecActive: cancelBackgroundMusic && aecTier === "aec" && aecReady

    readonly property bool overlayAtTop: overlayPosition === "top"

    // Live mic level while recording: rolling buffer of 0..1 peaks (one per
    // ~100ms), newest last, drives the overlay waveform and silence auto-stop
    readonly property int waveBarCount: 22
    property var levelHistory: []
    property bool voiceHeard: false
    property real lastVoiceAt: 0
    property int levelWarmup: 0
    // Adaptive noise floor (s16 peak units): captured levels depend on the
    // source's volume, so voice is "well above the recent quiet level"
    // rather than an absolute threshold
    property real noiseFloor: 500

    readonly property string activeAiKey: aiProvider === "google" ? googleApiKey : aiApiKey
    readonly property string activeAiModel: aiProvider === "google" ? googleModel : aiModel
    // Bare model name for display (drops the "vendor/" prefix)
    readonly property string activeAiModelShort: activeAiModel.split("/").pop()

    // Name shown in the "Transcribing (…)" status. faster-whisper is driven by
    // ctModel; whisper.cpp and whisper-server both derive it from modelPath
    // (selecting a model in settings hot-swaps the server to that file).
    readonly property string modelName: backend === "faster-whisper"
        ? ctModel
        : modelPath.split("/").pop().replace("ggml-", "").replace(".bin", "")

    // Whisper pre-flight: a local transcription needs both the whisper-cli
    // binary (executable) and the model file (readable). These are probed on
    // load, on popout opening and whenever settings change, so the
    // Record button and startRecording() gate reflect current state cheaply.
    // Until the async probe confirms them, both stay false and recording is
    // blocked in the UI. IPC startup performs its own fresh asynchronous probe.
    property bool whisperBinReady: false
    property bool modelFileReady: false
    // faster-whisper needs its command on PATH *and* the selected model
    // downloaded into fwModelsDir/<ctModel> (much like whisper.cpp needs its
    // .bin). Models are managed explicitly in settings — not fetched implicitly
    // on first use — so both must be present before recording is allowed.
    property bool fasterWhisperReady: false
    property bool fwModelReady: false
    // whisper-server answered its /health probe. Unlike the CLI backends this
    // can flip while the widget is idle (the server can be stopped/started any
    // time), so it's re-probed by every checkPreflight() pass.
    property bool whisperServerReady: false

    // Which backends are installed, in display order — drives the settings
    // picker and the "nothing installed" messaging.
    readonly property var availableBackends: {
        const list = []
        if (whisperBinReady) list.push("whisper.cpp")
        if (fasterWhisperReady) list.push("faster-whisper")
        if (whisperServerReady) list.push("whisper-server")
        return list
    }

    readonly property bool localReady: {
        if (backend === "faster-whisper")
            // needs the binary and the selected model downloaded
            return fasterWhisperReady && fwModelReady
        if (backend === "whisper-server")
            // the server bundles its own model; reachable == ready
            return whisperServerReady
        // whisper.cpp needs both the binary and the model file
        return whisperBinReady && modelFileReady
    }

    // Human-readable reason the local pipeline can't run yet ("" when ready),
    // shown in the popout and used as the blocked-start error message.
    readonly property string preflightReason: {
        if (localReady)
            return ""
        if (backend === "faster-whisper")
            return !fasterWhisperReady
                ? "faster-whisper not found — install whisper-ctranslate2 (see settings)"
                : "faster-whisper model not downloaded — download \"" + ctModel + "\" in settings"
        if (backend === "whisper-server")
            return "whisper-server not reachable at " + serverUrl + " — start it (see README)"
        if (!whisperBinReady && !modelFileReady)
            return "whisper-cli and model not found — check paths in settings"
        if (!whisperBinReady)
            return "whisper-cli not found (or not executable): " + whisperBin
        return "model not found: " + modelPath
    }

    // test -x / -r cover "exists and executable" / "exists and readable" in one
    // call each, and are false for an empty path — no separate existence check.
    // When the stored binary path doesn't resolve, fall back to locating one on
    // PATH so a fresh install works without the user entering anything.
    function checkPreflight() {
        Proc.runCommand("whisperer.preflight.bin." + instanceId,
                        ["test", "-x", whisperBin],
                        (out, code) => {
                            if (code === 0) {
                                root.whisperBinReady = true
                            } else {
                                root.whisperBinReady = false
                                root.detectWhisperBin()
                            }
                        })
        Proc.runCommand("whisperer.preflight.model." + instanceId,
                        ["test", "-r", modelPath],
                        (out, code) => root.modelFileReady = (code === 0))
        Proc.runCommand("whisperer.preflight.fwmodel." + instanceId,
                        ["test", "-f", fwModelsDir + "/" + ctModel + "/model.bin"],
                        (out, code) => root.fwModelReady = (code === 0))
        // /health answers 200 only once the server's model is loaded (503 while
        // loading), so -f covers both "not running" and "not ready yet".
        if (backend === "whisper-server") {
            Proc.runCommand("whisperer.preflight.server." + instanceId,
                            ["curl", "-sf", "--max-time", "2", "-o", "/dev/null",
                             serverUrl + "/health"],
                            (out, code) => root.whisperServerReady = (code === 0))
        }
        detectBackends()
    }

    // Probe faster-whisper on PATH so the settings picker can offer it only when
    // installed. whisper.cpp is covered separately by checkPreflight /
    // detectWhisperBin (it also needs a model file, not just a binary).
    function detectBackends() {
        Proc.runCommand("whisperer.detectBackends." + instanceId,
                        ["sh", "-c",
                         "command -v whisper-ctranslate2 >/dev/null 2>&1 && echo fw"],
                        (out, code) => {
                            root.fasterWhisperReady = (out || "").indexOf("fw") !== -1
                        })
    }

    // Ask the shell where whisper.cpp lives instead of trusting the stored path.
    // whisper-cli is its current binary name; some builds ship it as
    // whisper-cpp / whisper.cpp. On a hit we adopt and persist the path — the
    // save flows back through onPluginDataChanged — and mark the binary ready.
    function detectWhisperBin() {
        Proc.runCommand("whisperer.detectBin." + instanceId,
                        ["sh", "-c",
                         "command -v whisper-cli || command -v whisper-cpp || command -v whisper.cpp"],
                        (out, code) => {
                            const found = (out || "").trim()
                            if (code === 0 && found.length > 0) {
                                root.whisperBinReady = true
                                if (found !== root.whisperBin) {
                                    root.whisperBin = found
                                    PluginService.savePluginData(root.whispererId, "whisperBin", found)
                                }
                            }
                        })
    }

    // Custom vocabulary + snippet triggers, cleaned: the exact terms whisper
    // and the AI prompt should bias toward. Shared by vocabPrompt (below) and
    // aiSystemPrompt().
    function vocabWords() {
        return (customWords || [])
            .map(w => typeof w === "string" ? w : (w && w.word ? w.word : ""))
            .concat((snippets || []).map(s => s && s.trigger ? s.trigger : ""))
            .map(w => w.trim())
            .filter(w => w.length > 0)
    }

    // Custom vocabulary is fed to whisper as an initial prompt, which biases
    // decoding toward these spellings. Snippet triggers are included so they
    // transcribe verbatim and match.
    readonly property string vocabPrompt: {
        const words = vocabWords()
        return words.length > 0 ? "Glossary: " + words.join(", ") + "." : ""
    }

    // Overlay state
    readonly property bool overlayActive: sttState === "preparing" || sttState === "recording" || sttState === "stopping" || sttState === "cancelling" || sttState === "transcribing" || sttState === "polishing"
    // "aiError" keeps the overlay up with no linger timer — a sticky prompt that
    // holds until the user picks local-fallback or cancel.
    readonly property bool overlayShown: overlayActive || sttState === "aiError" || doneLingerTimer.running
    property bool overlayWindowVisible: false
    property string doneKind: ""   // "ok" | "error"
    property string doneText: ""
    // Provider failure reason shown in the sticky AI-error prompt
    property string aiErrorText: ""

    onOverlayShownChanged: {
        if (overlayShown) {
            overlayHideTimer.stop()
            overlayWindowVisible = true
        } else {
            overlayHideTimer.restart()
        }
    }

    function loadSettings() {
        backend = PluginService.loadPluginData(whispererId, "backend", "whisper.cpp")
        whisperBin = PluginService.loadPluginData(whispererId, "whisperBin", home + "/.local/bin/whisper-cli")
        modelPath = PluginService.loadPluginData(whispererId, "modelPath", home + "/.local/share/whisperer/models/ggml-base.en.bin")
        whisperUseGpu = PluginService.loadPluginData(whispererId, "whisperUseGpu", false)
        transcribeThreads = PluginService.loadPluginData(whispererId, "transcribeThreads", 4)
        ctModel = PluginService.loadPluginData(whispererId, "ctModel", "base.en")
        serverUrl = PluginService.loadPluginData(whispererId, "serverUrl", "http://127.0.0.1:8910")
        language = PluginService.loadPluginData(whispererId, "language", "en")
        translateToEnglish = PluginService.loadPluginData(whispererId, "translateToEnglish", false)
        typeText = PluginService.loadPluginData(whispererId, "typeText", true)
        copyText = PluginService.loadPluginData(whispererId, "copyText", true)
        soundCues = PluginService.loadPluginData(whispererId, "soundCues", true)
        customWords = PluginService.loadPluginData(whispererId, "customWords", [])
        snippets = PluginService.loadPluginData(whispererId, "snippets", [])
        aiProvider = PluginService.loadPluginData(whispererId, "aiProvider", "openrouter")
        loadApiKey("aiApiKey", k => aiApiKey = k)
        aiModel = PluginService.loadPluginData(whispererId, "aiModel", "google/gemini-3.5-flash")
        loadApiKey("googleApiKey", k => googleApiKey = k)
        googleModel = PluginService.loadPluginData(whispererId, "googleModel", "gemini-2.5-flash")
        aiStyle = PluginService.loadPluginData(whispererId, "aiStyle", "")
        overlayPosition = PluginService.loadPluginData(whispererId, "overlayPosition", "bottom")
        autoStopEnabled = PluginService.loadPluginData(whispererId, "autoStopEnabled", false)
        autoStopSeconds = PluginService.loadPluginData(whispererId, "autoStopSeconds", 3)
        cancelBackgroundMusic = PluginService.loadPluginData(whispererId, "cancelBackgroundMusic", false)
        history = PluginService.loadPluginData(whispererId, "history", [])
    }

    // API keys live in the login keyring (gnome-keyring, via secret-tool), never
    // in the plugin settings JSON — that file is world-readable and is often
    // synced into a dotfiles repo. Only a boolean "<key>Set" flag is persisted.
    readonly property string keyringService: "whisperer"

    // Look a key up from the keyring; if it isn't there but an older build left
    // a plaintext copy in the JSON, migrate that copy into the keyring once.
    function loadApiKey(attr, apply) {
        Proc.runCommand("whisperer.key.load." + attr + "." + instanceId,
                        ["secret-tool", "lookup", "service", keyringService, "key", attr],
                        (out, code) => {
                            let key = code === 0 ? out.replace(/\n+$/, "") : ""
                            if (key.length === 0) {
                                const legacy = PluginService.loadPluginData(whispererId, attr, "").trim()
                                if (legacy.length > 0) {
                                    key = legacy
                                    storeApiKey(attr, legacy)
                                }
                            }
                            apply(key)
                        })
    }

    // Write a key into the keyring. The secret goes through the environment, not
    // argv, so it never appears in the process list. On success the plaintext
    // JSON copy is purged and the "<attr>Set" flag is recorded.
    function storeApiKey(attr, key) {
        const p = Qt.createQmlObject('import Quickshell.Io; Process { running: false }', root)
        p.environment = ({ "PW_SECRET": key })
        p.command = ["sh", "-c",
                     "printf %s \"$PW_SECRET\" | secret-tool store --label=\"Whisperer API key\" service \"$1\" key \"$2\"",
                     "sh", keyringService, attr]
        p.exited.connect(code => {
            if (code === 0) {
                PluginService.savePluginData(whispererId, attr, "")
                PluginService.savePluginData(whispererId, attr + "Set", true)
            }
            p.destroy()
        })
        p.running = true
    }

    Component.onCompleted: {
        loadSettings()
        detectAudioCleanup()
        checkPreflight()
    }

    // The AEC module is deliberately NOT unloaded here: it lives in a detached
    // holder process (see spawnAecHolder) precisely so the whisperer-aec source
    // survives widget teardown — plugin reloads and shell restarts would
    // otherwise destroy and recreate it, and every recreation shows up in
    // PulseAudio clients as a brand-new input device. Unloading happens only
    // when the user turns the feature off. Clean up the current take here.
    Component.onDestruction: {
        shuttingDown = true
        ++startGeneration
        sttState = "idle"
        recorder.running = false
        silenceCheck.running = false
        transcriber.running = false
        aiTranscriber.running = false
        cleanupSession()
    }

    Connections {
        target: PluginService
        function onPluginDataChanged(pluginId) {
            if (pluginId === root.whispererId) {
                if (root.sttState === "preparing")
                    root.cancelRecording()
                root.loadSettings()
                // Re-run detection so toggling the setting live loads or unloads
                // the AEC module (and restores media if we were ducking).
                root.detectAudioCleanup()
                // Re-probe in case the binary/model path was just corrected.
                root.checkPreflight()
                if (!root.cancelBackgroundMusic)
                    root.restoreMedia()
            }
        }
    }

    // Pick the background-music strategy from what's actually available:
    // PipeWire echo cancellation if its module is installed and the daemon is
    // up, otherwise ducking media players if playerctl exists, otherwise nothing.
    // The module can live in different libdirs across distros, so glob for it.
    function detectAudioCleanup() {
        if (!cancelBackgroundMusic) {
            aecTier = "none"
            stopAecHolder()
            return
        }
        Proc.runCommand("whisperer.aec.detect." + instanceId,
            ["sh", "-c",
             "pw-cli info 0 >/dev/null 2>&1 || { echo none; exit 0; }; " +
             "for d in /usr/lib/pipewire-0.3 /usr/lib64/pipewire-0.3 /usr/lib/*/pipewire-0.3; do " +
             "[ -e \"$d/libpipewire-module-echo-cancel.so\" ] && { echo aec; exit 0; }; done; " +
             "command -v playerctl >/dev/null 2>&1 && echo duck || echo none"],
            (out, code) => {
                if (!root || root.shuttingDown)
                    return
                root.aecTier = (out || "").trim() || "none"
                if (root.aecTier === "aec") {
                    root.ensureAecModule()
                } else {
                    root.stopAecHolder()
                }
            })
    }

    // Arguments for libpipewire-module-echo-cancel. monitor.mode references the
    // default sink's monitor as the far-end signal instead of creating a virtual
    // sink, so nothing about the user's playback or default devices changes. The
    // source is named (for pw-record --target) and kept virtual/non-default so it
    // never steals mic input from other apps.
    function aecModuleArgs() {
        return '{ monitor.mode = true '
             + 'source.props = { node.name = "' + aecSourceName + '" '
             + 'node.description = "Whisperer (echo-cancelled mic)" '
             + 'node.virtual = true } '
             + 'capture.props = { node.passive = true } }'
    }

    // The module must outlive this widget instance: when a plugin-owned client
    // held it, every reload and shell restart destroyed and recreated the
    // whisperer-aec source, and each recreation appeared to PulseAudio clients
    // as a brand-new input device (Discord prompts to switch to it every time).
    // A detached holder keeps the module loaded across teardowns, so ensure-
    // AecModule() adopts the existing node and the device is created at most
    // once per login session. pw-cli keeps the module for exactly as long as it
    // stays connected, so the holder backgrounds it, traps TERM to kill it
    // (that's the unload path), and exits by itself when pw-cli dies with a
    // PipeWire restart. The flock guarantees a single holder even if several
    // widget instances race to spawn one.
    //
    // pw-cli must NOT see stdin EOF: on current PipeWire it busy-loops at 100%
    // CPU instead of idling once the pipe closes (issue #36). So the holder
    // feeds pw-cli through a FIFO whose write end it keeps open (fd 8, opened
    // read-write so the open never blocks) for the holder's whole life. The one
    // load-module line is written up front; pw-cli then blocks reading and idles
    // at ~0% CPU. Holding the write end in the shell itself — rather than a
    // trailing `sleep infinity` writer — means there is no extra process to
    // orphan when the holder exits or is re-spawned.
    function spawnAecHolder() {
        Quickshell.execDetached(["sh", "-c",
            'd="${XDG_RUNTIME_DIR:?}"; [ -d "$d" ] && [ -O "$d" ] || exit 1; ' +
            'exec 9>"$d/whisperer-aec-holder.lock"; ' +
            "flock -n 9 || exit 0; " +
            'f="$d/whisperer-aec-holder.fifo"; ' +
            'mkfifo -m600 "$f" 2>/dev/null || true; ' +
            'exec 8<>"$f"; ' +
            "pw-cli <&8 >/dev/null 2>&1 & " +
            'pw=$!; ' +
            "printf '%s\\n' 'load-module libpipewire-module-echo-cancel " + aecModuleArgs() + "' >&8; " +
            'trap \'kill "$pw" 2>/dev/null\' TERM INT; wait "$pw"'])
    }

    // Unload the module by killing the holder — its lock-file path doubles as
    // the pkill marker (bracket trick so the pattern never matches a caller).
    // Only the feature toggle ends up here, not widget teardown, so disabling
    // or removing the plugin with the feature on leaves the source until
    // logout. pkill exits 1 when no holder was running; that's not an error.
    function stopAecHolder() {
        aecReady = false
        Proc.runCommand("whisperer.aec.stop." + instanceId,
                        ["pkill", "-f", "whisperer-aec-holde[r]"], () => {})
    }

    // Make sure the echo-cancel source exists, spawning the holder if it
    // doesn't. Called on detection, before each recording, and from the
    // popout opening, so the source is recreated after a PipeWire restart.
    // Sets aecReady only once the node is confirmed; until then aecActive
    // stays false and recording uses the raw mic.
    function ensureAecModule(callback) {
        if (!cancelBackgroundMusic || aecTier !== "aec") {
            if (callback)
                callback()
            return
        }
        Proc.runCommand("whisperer.aec.check." + instanceId,
            ["sh", "-c",
             "pw-cli ls Node 2>/dev/null | grep -q 'node.name = \"" + aecSourceName + "\"'"],
            (out, code) => {
                if (!root || root.shuttingDown)
                    return
                if (code === 0) {
                    root.aecReady = true
                } else {
                    root.aecReady = false
                    root.spawnAecHolder()      // no-op if one is already up (flock)
                    aecRecheckTimer.restart()  // confirm the node appears
                }
                if (callback)
                    callback()
            })
    }

    // Duck fallback: pause only the players that are currently Playing, recording
    // their names so restoreMedia resumes exactly those (never un-pausing music
    // the user had already paused). Fire-and-forget, like the sound cues.
    function duckMedia() {
        if (!(cancelBackgroundMusic && aecTier === "duck") || !sessionDir)
            return
        Quickshell.execDetached(["sh", "-c",
            'umask 077; exec 9>"$1.lock" || exit 0; flock 9 || exit 1; ' +
            ': > "$1" || exit 0; ' +
            'playerctl -l 2>/dev/null | while IFS= read -r p; do ' +
            '[ "$(playerctl -p "$p" status 2>/dev/null)" = Playing ] && ' +
            '{ printf "%s\\n" "$p" >> "$1"; playerctl -p "$p" pause; }; done',
            "whisperer-duck", duckMarkerPath])
    }

    // Resume only the players paused by this take, then remove the marker.
    function restoreMedia() {
        if (!sessionDir)
            return
        Quickshell.execDetached(["sh", "-c",
            'umask 077; exec 9>"$1.lock" || exit 0; flock 9 || exit 1; ' +
            '[ -f "$1" ] || exit 0; ' +
            'while IFS= read -r p; do playerctl -p "$p" play 2>/dev/null; done < "$1"; ' +
            'rm -f -- "$1"', "whisperer-restore", duckMarkerPath])
    }

    function removeSessionDirectory(dir) {
        if (!dir)
            return
        // Detached cleanup must survive widget destruction. Arguments stay out
        // of shell source, including runtime paths containing quotes or spaces.
        // The same lock serializes ducking, restoring, and deletion so a quick
        // cancel cannot delete the marker before a player is paused.
        Quickshell.execDetached(["sh", "-c",
            'umask 077; exec 9>"$1/ducked.lock" || exit 0; flock 9 || exit 1; ' +
            'if [ -f "$1/ducked" ]; then ' +
            'while IFS= read -r p; do playerctl -p "$p" play 2>/dev/null; done < "$1/ducked"; fi; ' +
            'rm -rf -- "$1"', "whisperer-cleanup", dir])
    }

    function cleanupSession() {
        const dir = sessionDir
        sessionDir = ""
        removeSessionDirectory(dir)
    }

    // Probe only the chosen backend before opening the microphone. This is
    // asynchronous so IPC starts work even if cached UI readiness is stale.
    function checkRecordingReady(callback) {
        const selectedBackend = backend
        let command
        if (selectedBackend === "whisper-server") {
            command = ["curl", "-sf", "--max-time", "2", "-o", "/dev/null", serverUrl + "/health"]
        } else if (selectedBackend === "faster-whisper") {
            command = ["sh", "-c",
                       'command -v whisper-ctranslate2 >/dev/null && test -r "$1/model.bin"',
                       "whisperer", fwModelsDir + "/" + ctModel]
        } else {
            command = ["sh", "-c",
                       'test -r "$2" || exit 1; if test -x "$1"; then printf "%s\\n" "$1"; ' +
                       'else command -v whisper-cli || command -v whisper-cpp || command -v whisper.cpp; fi',
                       "whisperer", whisperBin, modelPath]
        }
        Proc.runCommand(null, command,
                        (out, code) => {
                            if (!root || root.shuttingDown)
                                return
                            if (code === 0 && selectedBackend === "whisper.cpp")
                                root.whisperBin = out.trim()
                            callback(code === 0)
                        })
    }

    function playCue(kind) {
        if (!soundCues)
            return
        const cues = {
            start: "Sounds/open.oga",
            done: "Sounds/close.oga",
            error: "Sounds/error.oga"
        }
        if (cues[kind]) {
            const path = decodeURIComponent(
                Qt.resolvedUrl(cues[kind]).toString().replace(/^file:\/\//, ""))
            Quickshell.execDetached(["pw-play", path])
        }
    }

    function toggleRecording() {
        if (sttState === "preparing")
            cancelRecording()
        else if (sttState === "recording")
            stopRecording()
        else if (sttState === "idle" || sttState === "error" || sttState === "aiError")
            startRecording(false)
    }

    // AI keybind: starts an AI-transcription session; pressed mid-recording it
    // upgrades the session to AI mode and stops, so either bind can finish
    function toggleAiRecording() {
        if (sttState === "preparing") {
            cancelRecording()
        } else if (sttState === "recording") {
            aiSession = true
            stopRecording()
        } else if (sttState === "idle" || sttState === "error" || sttState === "aiError") {
            if (activeAiKey.trim().length === 0) {
                if (typeof ToastService !== "undefined")
                    ToastService.showError("Whisperer: set an API key for the active AI provider in settings")
                startRecording(false)
            } else {
                startRecording(true)
            }
        }
    }

    function startRecording(aiEdit) {
        if (overlayActive)
            return
        cleanupSession()
        const generation = ++startGeneration
        aiSession = aiEdit === true
        sttState = "preparing"
        errorResetTimer.stop()
        const prepare = ready => {
            if (!root || root.shuttingDown || generation !== root.startGeneration)
                return
            if (!ready) {
                root.checkPreflight()
                root.fail("Selected transcription backend is unavailable. Check its binary, model or server in settings.")
                return
            }
            Proc.runCommand(null,
                            ["sh", "-c",
                             'd="${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is required}"; ' +
                             '[ -d "$d" ] && [ -O "$d" ] && [ -w "$d" ] || exit 1; ' +
                             'umask 077; mktemp -d "$d/whisperer.XXXXXXXXXX"'],
                            (out, code) => {
                                const dir = out.trim()
                                if (!root || root.shuttingDown || generation !== root.startGeneration) {
                                    if (code === 0 && dir)
                                        Quickshell.execDetached(["rm", "-rf", "--", dir])
                                    return
                                }
                                if (code !== 0 || !dir) {
                                    root.fail("Cannot create a private recording directory in XDG_RUNTIME_DIR")
                                    return
                                }
                                root.sessionDir = dir
                                root.beginRecording()
                            })
        }
        if (aiSession && activeAiKey.trim().length > 0)
            prepare(true)
        else
            checkRecordingReady(prepare)
    }

    function beginRecording() {
        sttState = "recording"
        elapsedSeconds = 0
        levelHistory = new Array(waveBarCount).fill(0)
        levelWarmup = 0
        voiceHeard = false
        noiseFloor = 500
        lastVoiceAt = Date.now()
        const dir = sessionDir
        const record = () => {
            if (!root || root.shuttingDown || root.sttState !== "recording" || root.sessionDir !== dir)
                return
            recorder.running = true
            playCue("start")
        }
        if (cancelBackgroundMusic && aecTier === "aec") {
            ensureAecModule(record)
        } else {
            if (cancelBackgroundMusic && aecTier === "duck")
                duckMedia()
            record()
        }
    }

    function handleLevel(peak) {
        // The first few chunks can carry the stream-start pop; skip them so
        // they neither jolt the waveform nor arm the auto-stop countdown
        if (levelWarmup < 3) {
            levelWarmup++
            return
        }
        // Bar height follows dB so it looks lively at any capture volume:
        // -50 dBFS (quiet) .. -10 dBFS (loud speech) maps to 0..1
        const db = 20 * Math.log10(Math.max(peak, 1) / s16PeakMax)
        levelHistory = levelHistory.slice(1).concat([Math.max(0, Math.min(1, (db + 50) / 40))])
        if (sttState !== "recording")
            return
        // Floor drops instantly on quieter samples and creeps up only on
        // non-voice chunks: letting it rise during speech makes it catch up
        // with the voice, which then reads as silence and trips the auto-stop
        // mid-sentence. The cap keeps the voice threshold below normal speech.
        const isVoice = peak > Math.max(250, noiseFloor * 3)
        if (peak < noiseFloor)
            noiseFloor = peak
        else if (!isVoice)
            noiseFloor = Math.min(peak, 1500, noiseFloor * 1.02 + 2)
        if (isVoice) {
            voiceHeard = true
            lastVoiceAt = Date.now()
        } else if (autoStopEnabled && voiceHeard
                   && Date.now() - lastVoiceAt >= autoStopSeconds * 1000) {
            stopRecording()
        }
    }

    function stopRecording() {
        restoreMedia()   // resume any ducked players (no-op if we didn't duck)
        if (!recorder.running) {
            cleanupSession()
            sttState = "idle"
            return
        }
        sttState = "stopping"
        // SIGINT lets pw-record finalize the WAV header
        recorder.signal(2)
    }

    // Abort the current recording without transcribing or typing anything.
    // Bound to Escape while the overlay holds focus, and exposed over IPC.
    function cancelRecording() {
        if (sttState === "preparing") {
            ++startGeneration
            finishCancel()
            return
        }
        if (sttState !== "recording" && sttState !== "stopping")
            return
        restoreMedia()   // resume any ducked players
        if (recorder.running) {
            // The "cancelling" sentinel tells recorder.onExited to tear down
            // instead of transcribing (stopping) or reporting a crash (recording).
            sttState = "cancelling"
            recorder.signal(2)   // SIGINT → onExited runs finishCancel()
        } else {
            finishCancel()
        }
    }

    function finishCancel() {
        sttState = "idle"
        aiSession = false
        doneKind = "error"
        doneText = "Cancelled"
        doneLingerTimer.restart()
        playCue("error")
        // Discard the partial WAV so it can never be picked up by a later run
        cleanupSession()
    }

    function fail(message) {
        cleanupSession()   // never leave media paused because a recording errored out
        console.warn("Whisperer:", message)
        sttState = "error"
        doneKind = "error"
        doneText = message
        doneLingerTimer.restart()
        playCue("error")
        // No toast — the overlay flash above already reports this. The message
        // is still logged via console.warn for after-the-fact debugging.
        errorResetTimer.restart()
    }

    function pushHistory(text) {
        const entries = history.slice()
        entries.unshift({ text: text, ts: Date.now() })
        if (entries.length > 20)
            entries.length = 20
        history = entries
        PluginService.savePluginData(whispererId, "history", entries)
    }

    function clearHistory() {
        history = []
        PluginService.savePluginData(whispererId, "history", [])
    }

    function noSpeech() {
        cleanupSession()
        sttState = "idle"
        doneKind = "error"
        doneText = "No speech detected"
        doneLingerTimer.restart()
        // No toast — the overlay flash above already reports this.
    }

    // Distil a provider failure into one human-readable line. Since curl runs
    // without -f, an HTTP error arrives as a JSON body on stdout (both providers
    // use { error: { message, code } }); network/timeout errors have no body and
    // land on stderr instead.
    function aiErrorReason(out, err, code) {
        try {
            const r = JSON.parse(out)
            if (r && r.error) {
                const e = r.error
                let msg = typeof e.message === "string" ? e.message
                        : typeof e === "string" ? e : ""
                msg = msg.replace(/\s+/g, " ").trim()
                if (msg.length > 180)
                    msg = msg.slice(0, 179) + "…"
                const status = e.code || e.status || ""
                return (status ? status + ": " : "") + (msg || "request failed")
            }
        } catch (x) {}
        const se = (err || "").replace(/\s+/g, " ").trim()
        if (se.length > 0)
            return se
        if (code === 28)
            return "Request timed out"
        return "Request failed (curl exit " + code + ")"
    }

    // AI transcription failed. Rather than silently dropping to local whisper,
    // surface the reason and hold a sticky prompt (no linger timer) until the
    // user chooses to fall back to local or cancel. Media is already restored by
    // stopRecording, so there's nothing to un-duck here.
    function enterAiError(reason) {
        console.warn("Whisperer: AI transcription failed:", reason)
        aiErrorText = reason
        doneKind = ""          // don't let a stale done-flash render behind the prompt
        sttState = "aiError"
        playCue("error")
    }

    // "Use local" from the sticky prompt: the WAV already passed the silence gate
    // for the AI attempt, so go straight to whisper (no re-gate).
    function fallbackToLocal() {
        if (sttState !== "aiError")
            return
        aiSession = false
        aiErrorText = ""
        sttState = "transcribing"
        const generation = startGeneration
        checkRecordingReady(ready => {
            if (!root || root.shuttingDown || generation !== root.startGeneration || root.sttState !== "transcribing")
                return
            if (ready)
                transcriber.running = true
            else
                root.fail("Local transcription backend is unavailable. Check settings.")
        })
    }

    // "Cancel" from the sticky prompt: discard the take, brief flash, back to idle.
    function cancelAiError() {
        if (sttState !== "aiError")
            return
        aiSession = false
        aiErrorText = ""
        sttState = "idle"
        doneKind = "error"
        doneText = "AI cancelled"
        doneLingerTimer.restart()
        cleanupSession()
    }

    // True if ch is a cased letter (any script), a digit, or an uncased-script
    // char (CJK etc.). Char-by-char rather than a \p{L}/\p{N} regex because
    // QML's V4 engine silently no-ops those property escapes.
    function isSpeechChar(ch) {
        return ch.toLowerCase() !== ch.toUpperCase()   // cased letter
            || (ch >= "0" && ch <= "9")                // digit
            || ch.charCodeAt(0) > 0x2E80               // CJK and other uncased scripts
    }

    // True if the string contains at least one letter (any script) or digit
    function hasSpeechChars(s) {
        for (const ch of s)
            if (isSpeechChar(ch))
                return true
        return false
    }

    // Loose comparison for spoken snippet triggers: case, punctuation, and
    // extra whitespace don't count. Non-speech chars collapse to spaces.
    function normalizePhrase(s) {
        let out = ""
        for (const ch of s.toLowerCase())
            out += isSpeechChar(ch) ? ch : " "
        return out.replace(/\s+/g, " ").trim()
    }

    function matchSnippet(text) {
        const spoken = normalizePhrase(text)
        if (spoken.length === 0)
            return null
        for (const s of (snippets || [])) {
            if (s && s.trigger && s.text && normalizePhrase(s.trigger) === spoken)
                return s
        }
        return null
    }

    function handleTranscript(rawText) {
        // Drop bracketed non-speech annotations ([BLANK_AUDIO], [MUSIC], ...)
        const text = rawText.replace(/\[[^\]]*\]/g, " ").replace(/\s+/g, " ").trim()
        // Parenthesized sound descriptions ((wind blowing), ...) don't count
        // as speech either, but are kept in the output if real words exist
        const speechOnly = text.replace(/\([^)]*\)/g, " ")
        if (!hasSpeechChars(speechOnly)) {
            sttState = "idle"
            noSpeech()
            return
        }
        sttState = "idle"
        const snippet = matchSnippet(text)
        if (snippet) {
            // literal "\n" in a snippet becomes a real newline when typed
            deliver(snippet.text.replace(/\\n/g, "\n"))
            return
        }
        deliver(text)
    }

    function deliver(text) {
        cleanupSession()
        pushHistory(text)
        if (copyText)
            Quickshell.execDetached(["dms", "cl", "copy", text])
        if (typeText)
            typeOut(text, 150)
        doneKind = "ok"
        doneText = text
        doneLingerTimer.restart()
        playCue("done")
    }

    function typeOut(text, delayMs) {
        pendingText = text
        typeDelayTimer.interval = delayMs || 150
        typeDelayTimer.restart()
    }

    function openSettingsPage() {
        Quickshell.execDetached(["dms", "ipc", "call", "settings", "openWith", "plugins"])
    }

    function formatElapsed() {
        const mins = Math.floor(elapsedSeconds / 60)
        const secs = elapsedSeconds % 60
        return mins + ":" + (secs < 10 ? "0" : "") + secs
    }

    function pillIcon() {
        switch (sttState) {
        case "recording":
        case "stopping":
            return "stop_circle"
        case "transcribing":
            return "graphic_eq"
        case "polishing":
            return "auto_awesome"
        case "aiError":
        case "error":
            return "mic_off"
        default:
            return "mic"
        }
    }

    function pillColor() {
        switch (sttState) {
        case "recording":
        case "stopping":
            return Theme.error
        case "transcribing":
        case "polishing":
            return Theme.primary
        case "aiError":
        case "error":
            return Theme.warning
        default:
            return Theme.widgetIconColor
        }
    }

    function stateLabel() {
        switch (sttState) {
        case "preparing":
            return "Preparing microphone…"
        case "recording":
            return "Recording · " + formatElapsed() + (aiSession ? " · AI" : "")
        case "stopping":
            return "Stopping…"
        case "transcribing":
            return (translateToEnglish ? "Translating (" : "Transcribing (") + modelName + ")…"
        case "polishing":
            return "Transcribing with AI (" + activeAiModelShort + ")…"
        case "aiError":
            return "AI failed — choose local or cancel"
        case "error":
            return doneText.length > 0 ? doneText : "Error"
        default:
            return "Idle"
        }
    }

    Process {
        id: recorder
        // Capture from the echo-cancelled source when it's active, otherwise the
        // default mic. aecActive already requires the source to be confirmed
        // ready, so a not-yet-warm source simply falls through to the raw mic.
        command: {
            const c = ["pw-record", "--rate", "16000", "--channels", "1", "--format", "s16"]
            if (root.aecActive)
                c.push("--target", root.aecSourceName)
            c.push(root.recordingPath)
            return ["sh", "-c", 'umask 077; exec "$@"', "whisperer-record"].concat(c)
        }
        onExited: exitCode => {
            if (root.shuttingDown)
                return
            if (root.sttState === "cancelling") {
                root.finishCancel()
            } else if (root.sttState === "stopping") {
                root.sttState = root.aiSession && root.activeAiKey.trim().length > 0 ? "polishing" : "transcribing"
                silenceCheck.running = true
            } else if (root.sttState === "recording") {
                root.fail("recorder exited unexpectedly (code " + exitCode + ")")
            }
        }
    }

    function levelMonitorCommand() {
        // Probe capabilities, including distro backports. Older pw-record uses
        // the filename extension to select libsndfile's native-endian RAW format.
        // The per-take symlink streams to stdout and is removed by take cleanup.
        const script = 'meter="$1/level-meter.raw"; shift; ' +
            'if LC_ALL=C pw-record --help 2>&1 | grep -q -- "--raw"; then ' +
            'pw-record --raw --rate 8000 --channels 1 --format s16 "$@" -; ' +
            'else ln -s /dev/stdout "$meter" || exit 1; ' +
            'pw-record --rate 8000 --channels 1 --format s16 "$@" "$meter"; fi | ' +
            "od -An -v -td2 -w2 | awk 'BEGIN {p=0} {v=$1<0?-$1:$1; if(v>p)p=v; if(++n>=800){print p; p=0; n=0; fflush()}}'"
        const command = ["sh", "-c", script, "whisperer-levels", root.sessionDir]
        if (root.aecActive)
            command.push("--target", root.aecSourceName)
        return command
    }

    // Live level meter: a second capture stream feeds a pipeline that prints
    // one peak sample value per 100ms (800 samples at 8kHz). Killing the sh
    // wrapper orphans the pipeline briefly; it self-destructs via SIGPIPE.
    Process {
        id: levelMonitor
        running: root.sttState === "recording"
        // Meter the same source the recorder captures, so the waveform and the
        // adaptive noise-floor/auto-stop logic react to the cleaned audio rather
        // than to music the recording no longer contains.
        command: root.levelMonitorCommand()
        stdout: SplitParser {
            onRead: data => root.handleLevel(parseInt(data.trim(), 10) || 0)
        }
    }

    // Re-runs ensureAecModule shortly after a holder spawn to flip aecReady once
    // the source node actually appears. (The module itself lives in the detached
    // holder — see spawnAecHolder; recording startup and popout opening
    // check again after a PipeWire restart.)
    Timer {
        id: aecRecheckTimer
        interval: 700
        onTriggered: root.ensureAecModule()
    }

    // Peak-level gate: silence skips transcription entirely
    Process {
        id: silenceCheck
        command: ["ffmpeg", "-hide_banner", "-i", root.recordingPath, "-af", "volumedetect", "-f", "null", "-"]
        stderr: StdioCollector {
            id: volumeOut
            waitForEnd: true
        }
        onExited: exitCode => {
            if (root.shuttingDown)
                return
            const match = volumeOut.text.match(/max_volume:\s*(-?[\d.]+)\s*dB/)
            if (exitCode === 0 && match && parseFloat(match[1]) < root.silenceThresholdDb)
                root.noSpeech()
            else if (root.sttState === "polishing")
                aiTranscriber.running = true
            else
                transcriber.running = true  // fail open: let whisper decide
        }
    }

    Process {
        id: transcriber
        command: root.backend === "whisper.cpp"
                 ? root.whisperCppCommand()
                 : root.backend === "whisper-server"
                 ? root.whisperServerCommand()
                 : root.fasterWhisperCommand()
        stdout: StdioCollector {
            id: transcriptOut
            waitForEnd: true
        }
        stderr: StdioCollector {
            id: transcriptErr
            waitForEnd: true
        }
        onExited: exitCode => {
            if (root.shuttingDown)
                return
            if (exitCode === 0)
                root.handleTranscript(transcriptOut.text)
            else
                root.fail(root.backend + " failed (code " + exitCode + "): "
                          + transcriptErr.text.trim().split("\n").slice(-1)[0])
        }
    }

    // whisper.cpp prints the transcript straight to stdout, which the
    // StdioCollector above captures directly. Don't pass --no-timestamps:
    // without timestamp tokens whisper.cpp can't tell where the last complete
    // segment ended, so it advances in fixed 30 s windows and loses words at
    // the boundaries. handleTranscript() strips the printed "[… --> …]" ranges.
    function whisperCppCommand() {
        const cmd = [whisperBin,
                     "-m", modelPath,
                     "-f", recordingPath,
                     "-l", language,
                     "-t", String(transcribeThreads),
                     "--no-prints", "--suppress-nst"]
        if (!whisperUseGpu)
            cmd.push("--no-gpu")
        if (translateToEnglish)
            cmd.push("-tr")
        if (vocabPrompt.length > 0)
            cmd.push("--prompt", vocabPrompt, "--carry-initial-prompt")
        return cmd
    }

    // whisper-ctranslate2 writes the transcript to a .txt file rather than
    // stdout, so we run it into a scratch dir with its own output discarded,
    // then cat the .txt back to stdout so the same StdioCollector /
    // handleTranscript path applies. --language is omitted for "auto" (the tool
    // auto-detects when the flag is absent; passing "auto" is an error).
    // int8 on CPU is the whole point of faster-whisper; "auto" picks int8 on CPU
    // and float16 on GPU. The model is the locally managed directory
    // (fwModelsDir/<ctModel>) — preflight guarantees it's downloaded first.
    function fasterWhisperCommand() {
        const args = ["whisper-ctranslate2", recordingPath,
                      "--task", translateToEnglish ? "translate" : "transcribe",
                      "--output_format", "txt",
                      "--threads", String(transcribeThreads),
                      "--device", "auto", "--compute_type", "auto",
                      "--model_directory", fwModelsDir + "/" + ctModel,
                      "--verbose", "False"]
        if (language !== "auto")
            args.push("--language", language)
        if (vocabPrompt.length > 0)
            args.push("--initial_prompt", vocabPrompt)
        // $@ is the tool invocation; --output_dir is appended so the .txt lands
        // in the scratch dir, then cat'd out. Exit status is the tool's.
        const script = 'd="$1/cli-out"; shift; umask 077; mkdir -m 700 "$d" || exit 1; '
                     + '"$@" --output_dir "$d" >/dev/null 2>&1; s=$?; '
                     + 'cat "$d"/*.txt 2>/dev/null; rm -rf -- "$d"; exit $s'
        return ["sh", "-c", script, "whisperer", sessionDir].concat(args)
    }

    // whisper-server does the same inference as whisper-cli but keeps the model
    // loaded between requests, so this only ships the recording and the
    // per-utterance options; model/threads/GPU were fixed when the server
    // started. The transcript comes back as the plain-text response body, which
    // lands on curl's stdout — same StdioCollector path as whisper.cpp. -f maps
    // HTTP errors to curl exit 22 so the onExited error path fires; the connect
    // timeout fails fast if the server died since the last preflight probe.
    // --form-string (not -F) for the option fields so values are passed verbatim
    // (with -F, curl would interpret @, < and ;type= inside the content).
    // no_timestamps must stay off for the same reason as in whisperCppCommand();
    // response_format=text never includes timestamps in the response.
    function whisperServerCommand() {
        const cmd = ["curl", "-sSf",
                     "--connect-timeout", "3", "--max-time", "600",
                     "-F", "file=@" + recordingPath,
                     "--form-string", "response_format=text",
                     "--form-string", "no_timestamps=false",
                     "--form-string", "suppress_nst=true",
                     "--form-string", "language=" + language]
        if (translateToEnglish)
            cmd.push("--form-string", "translate=true")
        if (vocabPrompt.length > 0)
            cmd.push("--form-string", "prompt=" + vocabPrompt,
                     "--form-string", "carry_initial_prompt=true")
        cmd.push(serverUrl + "/inference")
        return cmd
    }

    // AI transcription prompt: dictation rules plus the injected custom
    // vocabulary and snippet library
    function aiSystemPrompt() {
        let p = "You are a dictation engine. The user message contains an audio recording of dictated speech. "
              + "Transcribe it and output clear, well-formatted text: fix punctuation, casing, and grammar; "
              + "remove filler words, false starts, and repeated words; when the speaker corrects themselves, "
              + "keep only the corrected version; follow explicit formatting commands like 'new paragraph', "
              + "'new line', 'bullet list', or 'numbered list' instead of writing them out. When the speaker "
              + "commands a bullet list, put each item on its own line starting with '- '; for a numbered "
              + "list use '1. ', '2. ', and so on. Cues like 'next item', 'next bullet', or a spoken number "
              + "start a new item, and 'end of list' returns to normal text. Otherwise never insert paragraph "
              + "or line breaks on your own: pauses and topic changes are NOT breaks, and the whole output must "
              + "be a single line unless the speaker explicitly commands a break or a list. "
              + (translateToEnglish
                 ? "Translate the speech into English, preserving the meaning and tone of the speaker. "
                 : "Preserve the meaning, tone, and language of the speaker. ")
              + "Output ONLY the final text, with no preamble, quotes, or commentary."
        // Snippet triggers ride along so they transcribe verbatim and the
        // whole-dictation trigger match can fire on AI transcripts too
        const words = vocabWords()
        if (words.length > 0)
            p += "\n\nThe speaker often uses these terms; use these exact spellings when you hear them: "
               + words.join(", ") + "."
        if (aiStyle.trim().length > 0)
            p += "\n\nAdditional style instructions: " + aiStyle.trim()
        return p
    }

    // AI transcription: the WAV itself goes to an audio-capable model, which
    // transcribes and cleans up in one pass. The JSON payload is built here
    // and split around a placeholder; the shell splices the base64 audio in
    // between (base64 is JSON-safe). The key goes through the environment,
    // not argv, so it never shows up in the process list. The URL travels as
    // an argv parameter so the model name never touches the script text.
    Process {
        id: aiTranscriber
        environment: ({ "AI_API_KEY": root.activeAiKey })
        command: {
            const marker = "__PW_AUDIO_B64__"
            let payload, url, authHeader
            if (root.aiProvider === "google") {
                payload = JSON.stringify({
                    system_instruction: { parts: [{ text: root.aiSystemPrompt() }] },
                    contents: [{ parts: [
                        { inline_data: { mime_type: "audio/wav", data: marker } }
                    ] }]
                })
                url = "https://generativelanguage.googleapis.com/v1beta/models/"
                    + root.googleModel + ":generateContent"
                authHeader = " -H \"x-goog-api-key: $AI_API_KEY\""
            } else {
                payload = JSON.stringify({
                    model: root.aiModel,
                    messages: [
                        { role: "system", content: root.aiSystemPrompt() },
                        { role: "user", content: [
                            { type: "input_audio", input_audio: { data: marker, format: "wav" } }
                        ] }
                    ]
                })
                url = "https://openrouter.ai/api/v1/chat/completions"
                // X-Title: OpenRouter app attribution, usage shows per app name
                authHeader = " -H \"Authorization: Bearer $AI_API_KEY\""
                           + " -H 'X-Title: Whisperer'"
            }
            const idx = payload.indexOf(marker)
            return ["sh", "-c",
                    "{ printf %s \"$1\"; base64 -w0 \"$3\"; printf %s \"$2\"; } | " +
                    // No -f: on an HTTP error we want the JSON error body on stdout
                    // (parsed by aiErrorReason) rather than curl exiting empty.
                    "curl -sS --max-time 120" +
                    " -H 'Content-Type: application/json'" +
                    authHeader +
                    " -d @- \"$4\"",
                    "whisperer",
                    payload.slice(0, idx), payload.slice(idx + marker.length),
                    root.recordingPath, url]
        }
        stdout: StdioCollector {
            id: aiOut
            waitForEnd: true
        }
        stderr: StdioCollector {
            id: aiErr
            waitForEnd: true
        }
        onExited: exitCode => {
            if (root.shuttingDown)
                return
            if (exitCode === 0) {
                try {
                    const resp = JSON.parse(aiOut.text)
                    let content = null
                    if (resp && resp.choices && resp.choices[0] && resp.choices[0].message) {
                        // OpenAI-style (OpenRouter)
                        content = resp.choices[0].message.content
                    } else if (resp && resp.candidates && resp.candidates[0]
                               && resp.candidates[0].content && resp.candidates[0].content.parts) {
                        // Gemini API
                        content = resp.candidates[0].content.parts
                            .map(p => typeof p.text === "string" ? p.text : "").join("")
                    }
                    if (typeof content === "string") {
                        // Unlike handleTranscript, keep newlines — the model's
                        // formatting is the point of this mode
                        const text = content.trim()
                        root.sttState = "idle"
                        if (!root.hasSpeechChars(text)) {
                            root.noSpeech()
                            return
                        }
                        // Snippets fire here too, but only when the entire
                        // dictation matches a trigger — never inside longer text
                        const snippet = root.matchSnippet(text)
                        root.deliver(snippet ? snippet.text.replace(/\\n/g, "\n") : text)
                        return
                    }
                } catch (e) {}
            }
            // Don't silently drop to local — surface the reason and let the user
            // decide (local fallback or cancel) via the sticky overlay prompt.
            root.enterAiError(root.aiErrorReason(aiOut.text, aiErr.text, exitCode))
        }
    }

    // Small delay so the toggle click/hotkey is fully released before typing
    Timer {
        id: typeDelayTimer
        interval: 150
        onTriggered: typer.running = true
    }

    // Newlines are typed as Shift+Enter key events, not literal Returns:
    // wtype types "\n" as an Enter press, which submits chat-style inputs
    // mid-dictation. Shift+Enter inserts a line break in those instead.
    Process {
        id: typer
        command: ["sh", "-c",
                  'printf %s "$1" | { first=1; while IFS= read -r line || [ -n "$line" ]; do ' +
                  '[ "$first" -eq 0 ] && wtype -M shift -k Return -m shift; ' +
                  '[ -n "$line" ] && printf %s "$line" | wtype -; ' +
                  'first=0; done; }',
                  "whisperer", root.pendingText]
        onExited: exitCode => {
            if (root.shuttingDown)
                return
            if (exitCode !== 0)
                root.fail("wtype failed (code " + exitCode + ")")
        }
    }

    Timer {
        id: elapsedTimer
        interval: 1000
        repeat: true
        running: root.sttState === "recording"
        onTriggered: {
            root.elapsedSeconds++
            if (root.elapsedSeconds >= root.maxRecordSeconds)
                root.stopRecording()
        }
    }

    Timer {
        id: errorResetTimer
        interval: 5000
        onTriggered: {
            if (root.sttState === "error")
                root.sttState = "idle"
        }
    }

    Timer {
        id: doneLingerTimer
        interval: 2000
    }

    Timer {
        id: overlayHideTimer
        interval: 300
        onTriggered: {
            if (!root.overlayShown)
                root.overlayWindowVisible = false
        }
    }

    IpcHandler {
        target: "whisperer"

        function toggle(): string {
            root.toggleRecording()
            return root.sttState
        }

        function toggleAi(): string {
            root.toggleAiRecording()
            return root.sttState
        }

        function start(): string {
            if (root.sttState === "idle" || root.sttState === "error" || root.sttState === "aiError")
                root.startRecording(false)
            return root.sttState
        }

        function startAi(): string {
            if (root.sttState === "idle" || root.sttState === "error" || root.sttState === "aiError")
                root.toggleAiRecording()
            return root.sttState
        }

        function stop(): string {
            if (root.sttState === "recording")
                root.stopRecording()
            return root.sttState
        }

        function cancel(): string {
            root.cancelRecording()
            return root.sttState
        }

        function status(): string {
            return root.sttState
        }
    }

    // Speaker-style idle icon: three vertical bars, middle full height,
    // sides half height
    component WaveIcon: Item {
        id: wave
        property color barColor: Theme.widgetIconColor
        property int size: Theme.iconSize - 6
        implicitWidth: size
        implicitHeight: size
        width: implicitWidth
        height: implicitHeight

        Row {
            anchors.centerIn: parent
            spacing: Math.max(2, Math.round(wave.width * 0.15))

            Repeater {
                model: [0.5, 1.0, 0.5]

                Rectangle {
                    required property real modelData
                    width: Math.max(3, Math.round(wave.width * 0.17))
                    height: Math.max(4, Math.round(wave.height * 0.8 * modelData))
                    radius: width / 2
                    color: wave.barColor
                    anchors.verticalCenter: parent.verticalCenter
                }
            }
        }
    }

    horizontalBarPill: Component {
        Row {
            spacing: Theme.spacingXS

            WaveIcon {
                visible: root.sttState === "idle"
                barColor: root.pillColor()
                size: root.iconSizeLarge
                anchors.verticalCenter: parent.verticalCenter
            }

            DIcon {
                id: hIcon
                visible: root.sttState !== "idle"
                name: root.pillIcon()
                size: root.iconSizeLarge
                color: root.pillColor()
                anchors.verticalCenter: parent.verticalCenter

                SequentialAnimation on opacity {
                    running: root.sttState === "recording"
                    loops: Animation.Infinite
                    NumberAnimation { from: 1; to: 0.35; duration: 600 }
                    NumberAnimation { from: 0.35; to: 1; duration: 600 }
                    onRunningChanged: if (!running) hIcon.opacity = 1
                }
            }

            StyledText {
                visible: root.sttState === "recording" || root.sttState === "transcribing"
                text: root.sttState === "recording" ? root.formatElapsed() : "…"
                color: root.pillColor()
                font.pixelSize: Theme.barTextSize(root.barThickness)
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }

    verticalBarPill: Component {
        Column {
            spacing: Theme.spacingXS

            WaveIcon {
                visible: root.sttState === "idle"
                barColor: root.pillColor()
                size: root.iconSizeLarge
                anchors.horizontalCenter: parent.horizontalCenter
            }

            DIcon {
                id: vIcon
                visible: root.sttState !== "idle"
                name: root.pillIcon()
                size: root.iconSizeLarge
                color: root.pillColor()
                anchors.horizontalCenter: parent.horizontalCenter

                SequentialAnimation on opacity {
                    running: root.sttState === "recording"
                    loops: Animation.Infinite
                    NumberAnimation { from: 1; to: 0.35; duration: 600 }
                    NumberAnimation { from: 0.35; to: 1; duration: 600 }
                    onRunningChanged: if (!running) vIcon.opacity = 1
                }
            }
        }
    }

    // ── Bottom-center recording overlay ───────────────────────────────────

    readonly property var focusedScreen: {
        const focusedName = typeof CompositorService !== "undefined" && typeof CompositorService.getFocusedScreenName === "function"
            ? CompositorService.getFocusedScreenName() : ""
        if (!focusedName)
            return root.parentScreen

        return Quickshell.screens.find(screen => screen.name === focusedName) ?? root.parentScreen
    }

    PanelWindow {
        id: overlayWindow
        visible: root.overlayWindowVisible
        screen: root.focusedScreen
        color: "transparent"
        exclusionMode: ExclusionMode.Ignore
        WlrLayershell.layer: WlrLayer.Overlay
        WlrLayershell.namespace: "quickshell:whispererOverlay"
        // Grab the keyboard only while recording so Escape can cancel; focus is
        // released the moment recording stops, well before the transcript is
        // typed, so wtype still lands in the user's window.
        WlrLayershell.keyboardFocus: root.sttState === "recording" ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

        anchors.bottom: !root.overlayAtTop
        anchors.top: root.overlayAtTop
        margins.bottom: root.overlayAtTop ? 0 : Theme.spacingXL * 2
        margins.top: root.overlayAtTop ? Theme.spacingXL * 2 : 0
        implicitWidth: root.sttState === "aiError" ? 420 : 360
        implicitHeight: root.sttState === "aiError" ? 200 : 100

        Rectangle {
            id: overlayCard
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: root.overlayAtTop ? undefined : parent.bottom
            anchors.top: root.overlayAtTop ? parent.top : undefined
            // Slides toward the nearest screen edge while fading out
            anchors.bottomMargin: root.overlayShown ? Theme.spacingM : -Theme.spacingS
            anchors.topMargin: root.overlayShown ? Theme.spacingM : -Theme.spacingS
            width: root.sttState === "aiError" ? 400 : 340
            height: root.sttState === "aiError" ? 156 : 72
            radius: root.sttState === "aiError" ? Theme.cornerRadius : height / 2
            color: Theme.surfaceContainer
            border.width: 1
            border.color: Qt.alpha(root.sttState === "recording" || root.sttState === "aiError" ? Theme.error : Theme.primary, 0.35)
            opacity: root.overlayShown ? 1 : 0

            Behavior on opacity {
                NumberAnimation { duration: 220; easing.type: Easing.OutCubic }
            }
            Behavior on anchors.bottomMargin {
                NumberAnimation { duration: 220; easing.type: Easing.OutCubic }
            }
            Behavior on anchors.topMargin {
                NumberAnimation { duration: 220; easing.type: Easing.OutCubic }
            }

            MouseArea {
                anchors.fill: parent
                cursorShape: root.sttState === "recording" ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: {
                    if (root.sttState === "recording")
                        root.stopRecording()
                }
            }

            // Catches Escape while the overlay owns the keyboard (recording).
            // forceActiveFocus on entry because the surface only just grabbed
            // the keyboard, so the item isn't focused yet by default.
            Item {
                id: escCatcher
                anchors.fill: parent
                focus: true
                Keys.onEscapePressed: event => {
                    if (root.sttState === "aiError")
                        root.cancelAiError()
                    else
                        root.cancelRecording()
                    event.accepted = true
                }
                Connections {
                    target: root
                    function onSttStateChanged() {
                        if (root.sttState === "recording")
                            escCatcher.forceActiveFocus()
                    }
                }
            }

            // Recording: red dot + live waveform + elapsed
            Row {
                anchors.centerIn: parent
                spacing: Theme.spacingM
                visible: root.sttState === "recording" || root.sttState === "stopping"

                Rectangle {
                    id: recDot
                    width: 12
                    height: 12
                    radius: 6
                    color: Theme.error
                    anchors.verticalCenter: parent.verticalCenter

                    SequentialAnimation on opacity {
                        running: root.sttState === "recording" && overlayWindow.visible
                        loops: Animation.Infinite
                        NumberAnimation { from: 1; to: 0.3; duration: 550 }
                        NumberAnimation { from: 0.3; to: 1; duration: 550 }
                        onRunningChanged: if (!running) recDot.opacity = 1
                    }
                }

                // Scrolling waveform of real mic levels, newest on the right
                Row {
                    id: waveform
                    spacing: 3
                    anchors.verticalCenter: parent.verticalCenter

                    Repeater {
                        model: root.waveBarCount

                        Rectangle {
                            required property int index
                            width: 4
                            height: 5 + 31 * (root.levelHistory[index] || 0)
                            radius: 2
                            color: Theme.error
                            anchors.verticalCenter: parent.verticalCenter

                            Behavior on height {
                                NumberAnimation { duration: 110; easing.type: Easing.OutQuad }
                            }
                        }
                    }
                }

                StyledText {
                    text: root.formatElapsed()
                    color: Theme.surfaceText
                    font.pixelSize: Theme.fontSizeLarge
                    font.weight: Font.Medium
                    anchors.verticalCenter: parent.verticalCenter
                }

                DIcon {
                    visible: root.aiSession
                    name: "auto_awesome"
                    size: Theme.iconSize - 8
                    color: Theme.primary
                    anchors.verticalCenter: parent.verticalCenter
                }
            }

            // Transcribing / AI cleanup: bouncing dots + label
            Row {
                anchors.centerIn: parent
                spacing: Theme.spacingM
                visible: root.sttState === "preparing" || root.sttState === "transcribing" || root.sttState === "polishing"

                Row {
                    spacing: 5
                    anchors.verticalCenter: parent.verticalCenter

                    Repeater {
                        model: 3

                        Rectangle {
                            id: bounceDot
                            required property int index
                            width: 9
                            height: 9
                            radius: 4.5
                            color: Theme.primary
                            anchors.verticalCenter: parent.verticalCenter

                            SequentialAnimation on scale {
                                running: (root.sttState === "preparing" || root.sttState === "transcribing" || root.sttState === "polishing") && overlayWindow.visible
                                loops: Animation.Infinite
                                PauseAnimation { duration: bounceDot.index * 160 }
                                NumberAnimation { from: 1; to: 1.6; duration: 240; easing.type: Easing.OutQuad }
                                NumberAnimation { from: 1.6; to: 1; duration: 240; easing.type: Easing.InQuad }
                                PauseAnimation { duration: (2 - bounceDot.index) * 160 }
                                onRunningChanged: if (!running) bounceDot.scale = 1
                            }
                        }
                    }
                }

                StyledText {
                    text: root.stateLabel()
                    color: Theme.surfaceText
                    font.pixelSize: Theme.fontSizeMedium
                    anchors.verticalCenter: parent.verticalCenter
                }
            }

            // Done / error flash
            Row {
                anchors.centerIn: parent
                spacing: Theme.spacingS
                visible: !root.overlayActive && root.sttState !== "aiError" && root.doneKind.length > 0

                DIcon {
                    name: root.doneKind === "ok" ? "check_circle" : "error"
                    size: Theme.iconSize
                    color: root.doneKind === "ok" ? Theme.primary : Theme.warning
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    text: root.doneText
                    color: Theme.surfaceText
                    font.pixelSize: Theme.fontSizeMedium
                    width: Math.min(implicitWidth, 250)
                    wrapMode: Text.Wrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                    anchors.verticalCenter: parent.verticalCenter
                }
            }

            // AI failed: sticky prompt held open (no linger timer) until the user
            // picks a local fallback or cancels.
            Column {
                anchors.centerIn: parent
                width: parent.width - Theme.spacingXL * 2
                spacing: Theme.spacingS
                visible: root.sttState === "aiError"

                Row {
                    anchors.horizontalCenter: parent.horizontalCenter
                    spacing: Theme.spacingXS

                    DIcon {
                        name: "error"
                        size: Theme.iconSize
                        color: Theme.error
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    StyledText {
                        text: "AI transcription failed"
                        color: Theme.surfaceText
                        font.pixelSize: Theme.fontSizeMedium
                        font.weight: Font.Medium
                        anchors.verticalCenter: parent.verticalCenter
                    }
                }

                StyledText {
                    width: parent.width
                    text: root.aiErrorText
                    color: Theme.surfaceVariantText
                    font.pixelSize: Theme.fontSizeSmall
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    maximumLineCount: 3
                    elide: Text.ElideRight
                }

                Row {
                    anchors.horizontalCenter: parent.horizontalCenter
                    spacing: Theme.spacingM
                    topPadding: Theme.spacingXS

                    // Fall back to local whisper (disabled if local isn't ready)
                    DButton {
                        text: "Use local"
                        iconName: "graphic_eq"
                        buttonHeight: 32
                        enabled: root.localReady
                        onClicked: root.fallbackToLocal()
                    }

                    // Discard the recording
                    DButton {
                        text: "Cancel"
                        buttonHeight: 32
                        onClicked: root.cancelAiError()
                    }
                }
            }

            // Cancel hint, tucked against the bottom edge while recording
            StyledText {
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 5
                text: "Esc to cancel · click or keybind to finish"
                font.pixelSize: Theme.fontSizeSmall - 1
                color: Theme.surfaceVariantText
                opacity: 0.7
                visible: root.sttState === "recording"
            }
        }
    }

    // Right-click the pill is a quick toggle for local dictation. Left-click is
    // left as the default (open the popout) on purpose: left-clicking a status
    // pill to open its popout is muscle memory, so binding recording to it caused
    // accidental recordings — right-click isn't a reflexive gesture, so it's safe.
    pillRightClickAction: () => root.toggleRecording()

    // ── Popout: status, actions, transcript history ────────────────────────

    popoutWidth: 380
    popoutHeight: 460

    popoutContent: Component {
        PopoutComponent {
            id: popoutRoot
            headerText: "Whisperer"
            detailsText: "Local dictation · " + root.modelName + " · Record below, IPC, or a keybind"
            showCloseButton: true

            // Re-probe each time the popout opens, so a binary/model installed
            // after startup (without touching settings) is picked up and the
            // Record button ungates without a restart. parentPopout is wired by
            // the popout Loader once this content is loaded.
            Connections {
                target: popoutRoot.parentPopout
                function onShouldBeVisibleChanged() {
                    if (popoutRoot.parentPopout && popoutRoot.parentPopout.shouldBeVisible) {
                        root.checkPreflight()
                        root.ensureAecModule()
                    }
                }
            }

            headerActions: Component {
                Row {
                    spacing: Theme.spacingXS

                    DActionButton {
                        iconName: "settings"
                        iconColor: Theme.surfaceVariantText
                        buttonSize: 28
                        tooltipText: "Settings & models"
                        tooltipSide: "bottom"
                        onClicked: {
                            popoutRoot.closePopout()
                            root.openSettingsPage()
                        }
                    }

                    DActionButton {
                        iconName: "delete_sweep"
                        iconColor: Theme.surfaceVariantText
                        buttonSize: 28
                        tooltipText: "Clear history"
                        tooltipSide: "bottom"
                        onClicked: root.clearHistory()
                    }
                }
            }

            Column {
                width: parent.width
                spacing: Theme.spacingM

                // Recording control card
                StyledRect {
                    width: parent.width
                    height: 64
                    radius: Theme.cornerRadius
                    color: Theme.surfaceContainerHigh

                    Column {
                        anchors.left: parent.left
                        anchors.leftMargin: Theme.spacingM
                        anchors.right: recControls.left
                        anchors.rightMargin: Theme.spacingM
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 1

                        StyledText {
                            width: parent.width
                            elide: Text.ElideRight
                            text: root.stateLabel()
                            font.weight: Font.Medium
                            color: root.pillColor()
                        }

                        StyledText {
                            width: parent.width
                            elide: Text.ElideRight
                            // Surface the pre-flight problem when idle so the user
                            // sees why Record is disabled without recording first.
                            text: (root.sttState === "idle" && !root.localReady)
                                  ? root.preflightReason
                                  : (root.aiSession ? ("AI · " + root.activeAiModelShort) : ("Local · " + root.modelName))
                            font.pixelSize: Theme.fontSizeSmall
                            color: (root.sttState === "idle" && !root.localReady)
                                   ? Theme.warning : Theme.surfaceVariantText
                        }
                    }

                    Row {
                        id: recControls
                        anchors.right: parent.right
                        anchors.rightMargin: Theme.spacingM
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: Theme.spacingS

                        DButton {
                            text: root.sttState === "preparing" ? "Cancel" : root.sttState === "recording" ? "Stop" : "Record"
                            iconName: root.sttState === "recording" ? "stop" : "mic"
                            buttonHeight: 36
                            // Local dictation needs the whisper pipeline; Stop is
                            // always allowed so an in-flight recording can end.
                            enabled: root.sttState === "preparing" || root.sttState === "recording" || (!root.overlayActive && root.localReady)
                            onClicked: root.toggleRecording()
                        }

                        DActionButton {
                            iconName: "auto_awesome"
                            tooltipText: root.sttState === "recording"
                                         ? "Stop & transcribe with AI"
                                         : (root.localReady || root.activeAiKey.trim().length > 0
                                            ? "Record with AI transcription"
                                            : root.preflightReason)
                            tooltipSide: "bottom"
                            buttonSize: 36
                            // AI needs either a key (API transcription) or the
                            // local pipeline (its fallback) to be viable.
                            enabled: root.sttState === "preparing" || root.sttState === "recording" || (!root.overlayActive && (root.localReady || root.activeAiKey.trim().length > 0))
                            onClicked: root.toggleAiRecording()
                        }
                    }
                }

                // Discoverability: right-click-to-dictate isn't an obvious gesture
                // on a status pill, so spell it out. Hidden while active so it
                // doesn't distract mid-recording.
                Row {
                    width: parent.width
                    spacing: Theme.spacingXS
                    visible: !root.overlayActive

                    DIcon {
                        id: hintIcon
                        name: "mouse"
                        size: Theme.fontSizeSmall + 2
                        color: Theme.surfaceVariantText
                        anchors.verticalCenter: parent.verticalCenter
                    }

                    StyledText {
                        width: parent.width - hintIcon.width - parent.spacing
                        text: "Tip: right-click the pill to dictate without opening this"
                        font.pixelSize: Theme.fontSizeSmall
                        color: Theme.surfaceVariantText
                        wrapMode: Text.WordWrap
                        anchors.verticalCenter: parent.verticalCenter
                    }
                }

                StyledText {
                    text: "Recent transcripts (click to copy)"
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                    visible: root.history.length > 0
                }

                StyledRect {
                    width: parent.width
                    height: 296
                    radius: Theme.cornerRadius
                    color: Theme.surfaceContainerHigh

                    StyledText {
                        visible: root.history.length === 0
                        anchors.centerIn: parent
                        width: parent.width - Theme.spacingXL * 2
                        horizontalAlignment: Text.AlignHCenter
                        text: "No transcripts yet — hit the mic and start talking."
                        font.pixelSize: Theme.fontSizeSmall
                        color: Theme.surfaceVariantText
                        wrapMode: Text.Wrap
                    }

                    DListView {
                        anchors.fill: parent
                        anchors.margins: Theme.spacingS
                        clip: true
                        spacing: Theme.spacingXS
                        model: root.history

                        delegate: Rectangle {
                            required property var modelData
                            required property int index

                            width: ListView.view.width
                            height: entryColumn.implicitHeight + Theme.spacingM
                            radius: Theme.cornerRadius
                            color: entryArea.containsMouse ? Theme.surfaceContainerHighest : "transparent"

                            MouseArea {
                                id: entryArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    Quickshell.execDetached(["dms", "cl", "copy", modelData.text])
                                    if (typeof ToastService !== "undefined")
                                        ToastService.showInfo("Copied to clipboard")
                                }
                            }

                            Column {
                                id: entryColumn
                                anchors.left: parent.left
                                anchors.right: retypeButton.left
                                anchors.leftMargin: Theme.spacingM
                                anchors.rightMargin: Theme.spacingS
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 2

                                StyledText {
                                    width: parent.width
                                    text: modelData.text
                                    color: Theme.surfaceText
                                    font.pixelSize: Theme.fontSizeSmall
                                    wrapMode: Text.Wrap
                                    maximumLineCount: 2
                                    elide: Text.ElideRight
                                }

                                StyledText {
                                    text: Qt.formatDateTime(new Date(modelData.ts), "hh:mm · MMM d")
                                    color: Theme.surfaceVariantText
                                    font.pixelSize: Theme.fontSizeSmall - 1
                                }
                            }

                            DActionButton {
                                id: retypeButton
                                iconName: "keyboard"
                                tooltipText: "Type at cursor"
                                buttonSize: 30
                                anchors.right: parent.right
                                anchors.rightMargin: Theme.spacingS
                                anchors.verticalCenter: parent.verticalCenter
                                onClicked: {
                                    popoutRoot.closePopout()
                                    // give focus time to return to the previous window
                                    root.typeOut(modelData.text, 450)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
