<p align="center"><img src="docs/media/icon-512.png" width="128" alt="Prism"></p>

# Prism

> **Branch status**
> Smart Cache is an experiment on hold. See the [investigation and known limitations](docs/smart-cache-investigation.md). This branch is unsuitable for merging into `next`.

Take the vocals out of anything.

Prism is a realtime stem-splitter for Mac, allowing you to take vocals out of any audio, as it plays. Turn the singer off in Spotify, Apple Music, YouTube or any app, and keep the song.

**[Download Prism for Mac](https://github.com/mattfalconer/prism/releases/latest/download/Prism.dmg)** · macOS 26 or later · Apple silicon

More at [prism.mattfalconer.com](https://prism.mattfalconer.com).

## Presets

- **Original:** the song as recorded.
- **Instrumental:** everything except the vocals.
- **Karaoke:** the vocals turned down to a faint guide, so you can sing the lead.
- **A Cappella:** only the vocals.
- **Rhythm:** only the drums and bass.

Every stem also has its own level, mute and solo.

## Good to know

- Prism works with Spotify, Apple Music, YouTube, TIDAL, Deezer, Amazon Music, Safari and Chrome, or every sound your Mac makes with All Mac Audio.
- It needs a one-time 700 MB download to split music. After that it works offline, and nothing you play is uploaded. It checks for updates once a day.
- BS-RoFormer typically plays about 3 seconds behind the original in Responsive, 5 in Balanced or 8 in Studio. Prism can wait longer when the Mac needs more time to separate the audio. It keeps your chosen preset.

## How it works

- Prism taps the chosen app's audio (or the whole Mac's) with a Core Audio process tap, which mutes the original while Prism plays its own mix.
- `Packages/StemSeparation` splits the stream into six stems on the GPU with MLX: BS-Roformer, run a few seconds behind real time by `StreamingSeparator`.
- BS-RoFormer and Inst HQ3 learn from recent processing times on this Mac. Prism keeps separate estimates for each model, latency plan and power condition. It stores only timings and dates in preferences. Samples older than 30 days are ignored.
- The mixer applies the preset and each stem's level, mute and solo, and plays the result.
- On first run Prism downloads the public BS-Roformer SW checkpoint (699 MB), checks its SHA-256 and converts it to MLX weights in `~/Library/Application Support/Prism/Models`.

## Native macOS Separation Models

On compatible macOS builds, open the **…** menu and choose a native option under **Separation Model**. Native options run with much lower latency than BS-RoFormer SW and show two faders, **Vocals** and **Backing Track** (BS-RoFormer SW remains the default for the six-stem mixer and latency presets):

- **Apple Audio Mix (Experimental):** uses macOS's single-stage `D_FOA` dialogue model (~213 ms latency). Depends on undocumented macOS audio units and tunings; Prism verifies initialization before offering it.
- **Apple Sound Isolation:** uses Apple's public `AUSoundIsolation` Audio Unit in High Quality Voice mode (~133 ms latency, lowest CPU).

To exercise a native playback pipeline with a local file, use `Prism --live-test <audio> --model appleAudioMix --offset 0` or `--model appleSoundIsolation`.

## Inst HQ3 (Experimental)

In **More → Separation Model**, select **Inst HQ3 (Experimental)**. Prism downloads the 67 MB FP32 MLX weights directly from the conversion publisher on first selection, verifies them, and saves a local copy. Inst HQ3 shows **Vocals** and **Backing Track** faders. [Model card](https://huggingface.co/ssmall256/mlx-audio-separator/blob/main/cards/uvr-mdx-net-inst-hq3.md) · [Third-party notices](THIRD_PARTY_NOTICES.md#inst-hq3-weights)

## Build it yourself

You need a Mac with Apple silicon, macOS 26, Xcode 26 with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
git clone https://github.com/mattfalconer/prism
cd prism/Prism
xcodegen generate
open Prism.xcodeproj
```

Choose your own team under Signing & Capabilities (or set `DEVELOPMENT_TEAM` in `project.yml`), then run. The first time Prism listens to an app, macOS asks for permission to capture its audio.

Use a **Release** build for performance measurements so Xcode optimizes the Swift packages as well as the app.

`Packages/StemSeparation` is a standalone Swift package. Its tests that need the model read file paths from environment variables; see the top of `StemSeparationTests.swift`.

### Inst HQ3 live testing

The live plan uses 1.46 seconds of context, 300 ms steps and 80 ms lookahead. Run the live test with a local audio file and the installed weights.

```sh
Prism --live-test mix.wav --model inst-hq3 --offset 0 --seconds 30 --out live-hq3
```

Use `--hq3-weights model.safetensors` to supply a local copy of the verified weights. Add `--reference-backing backing.wav` to measure delay and separation quality against an aligned backing-track reference.

## Licence

Prism is free software under the GNU General Public License v3.0; see [`LICENSE`](LICENSE). Credits for the code it builds on are in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

The website lives in `docs/` and is served at [prism.mattfalconer.com](https://prism.mattfalconer.com).
