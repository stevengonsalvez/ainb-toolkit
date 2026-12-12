# demo

Film any running app as real product footage, compose that footage into a styled
walkthrough video, then export it for places a video player does not reach. Four skills:

| Skill | Does |
|---|---|
| `demo:capture` | Drives a real browser through an app with Playwright and records it: real clicks, real navigation, sharp in-browser camera zooms. Emits per-chapter mp4 plus `events.json` (timed marks with element rects and the camera box). |
| `demo:compose` | Turns that output plus a small config into the finished video: spotlight and short label at each mark, chapter cards, sound effects timed from the capture, optional music bed and narration whose words fire the spotlights, -14 LUFS mix, WebVTT captions and chapters; landscape, square or a 9:16 vertical cut whose crop follows the action. Renders with HyperFrames. |
| `demo:export` | Turns the finished demo into a README bundle (looping GIF, animated WebP, poster and a `<picture>` snippet that shows reduced-motion readers the poster) and a self-contained interactive click-through page, one step per mark, from the capture's lossless frames. |
| `demo:brag` | Routes to the upstream [brag](https://github.com/latent-spaces/brag) skill for a launch video read from a repository rather than a running app. |

```
beats.mjs ──▶ demo:capture ──▶ takes/<chapter>.mp4 + events.json ──▶ demo:compose ──▶ demo.mp4
                   │                                                      │       │
             real clicks, zooms                             spotlights, labels,   ▼
                                                            cards           demo:export
                                                                      GIF/WebP/poster + click-through
```

## Install

```bash
claude plugin marketplace add stevengonsalvez/plugly-toolkit
claude plugin install demo@plugly-toolkit
```

`brag` installs alongside it as a declared dependency, from its own repository.

Other harnesses:

```bash
# Codex
codex plugin marketplace add stevengonsalvez/plugly-toolkit
codex plugin add demo@plugly-toolkit

# Copilot CLI
copilot plugin marketplace add stevengonsalvez/plugly-toolkit
copilot plugin install demo@plugly-toolkit

# Antigravity (local path install, from a checkout of this repo)
agy plugin install ./plugins/demo
```

None of these resolve plugin dependencies, so `demo:brag` needs brag installed by hand there.
The commands per harness are in `skills/brag/SKILL.md`.

`demo:capture` drives Playwright, so install its dependencies once, inside the skill
directory, following the setup section of its SKILL.md. Browsers and `node_modules` are not
committed to this repository.

## Which skill

- A logged-in app whose UI you want to show: `demo:capture`, then `demo:compose`.
- A demo for a README, docs page or anywhere without a video player: `demo:export` after
  `demo:compose` (a looping GIF bundle, or an interactive click-through).
- A repository you want to announce: `demo:brag`.
- Re-cutting existing footage with different labels or branding: `demo:compose` alone. The
  capture stays annotation-free so annotations are re-timeable without re-recording.

## Design

Capture and composition are separate on purpose. HyperFrames renders video from HTML and
cannot drive an authenticated app, which is why the footage is captured first and composed
after. Nothing brand-specific lives in the code path: colours, fonts, chapter titles and card
copy come from a config file, and each skill ships a worked example.

## Third-party contents

| What | Where | Licence |
|---|---|---|
| brag | not vendored; installed from [latent-spaces/brag](https://github.com/latent-spaces/brag) as a plugin dependency | MIT |
| GSAP 3.14.2 (generated local file) | generated compose and caption HTML | GSAP standard "no charge" licence |
| Fraunces, IBM Plex Sans (woff2) | `skills/compose/examples/ferry/fonts/` | SIL Open Font Licence 1.1 |

The fonts are example assets for the worked ferry example. Supply your own in your config's `theme.fonts`.
