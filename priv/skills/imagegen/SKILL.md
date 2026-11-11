---
name: imagegen
description: Generate or edit images with deliberate art direction, references, and visual review. Use for illustrations, photographs, concept art, game assets, textures, or image variants, especially when avoiding generic AI-generated aesthetics. Prefer editable SVG, diagrams, or code when exact structure matters more than a bitmap.
license: Apache-2.0
compatibility: Requires Albedo's imagegen extension and an enabled image-generation driver; all calls run inside Python cells.
---

# Image generation and editing

Make an image that serves the brief, not an interchangeable demonstration of the
model. Preserve the user's chosen style and constraints. A requested glossy
render, anime drawing, or cinematic photograph is valid; do not override it with
your own taste.

This workflow adapts OpenAI's imagegen skill, with subject-grounded design
principles informed by Anthropic's frontend-design skill. See
[sources and changes](SOURCES.md) and [licence](LICENSE.txt).

## 1. Decide what should be made

- Identify the image's job, audience, placement, subject, and important
  constraints. Ask only about missing information that would materially change
  the result; otherwise proceed with reasonable assumptions.
- Use generation for bitmap assets: photographs, illustrations, concept art,
  sprites, textures, and appropriate mockups. Do not substitute a coded
  placeholder when the user requested an actual image.
- Prefer existing editable assets, SVG, Mermaid, HTML/CSS, or canvas for exact
  diagrams, data, typography, icons, and functioning UI. An illustrated
  explainer can combine a generated image with deterministic labels; do not
  treat generated text or relationships as verified facts.
- Distinguish a new image with references from an edit whose existing content
  must be preserved. Label each reference's role: identity, composition, medium,
  palette, or edit target. Inspect references rather than inventing their
  contents.
- Establish the authorized generation scope. A request for one image does not
  authorize an unbounded search or a batch of alternatives. Additional revisions
  consume quota; keep them within the user's authorization.

## 2. Choose a visual direction, not a bag of adjectives

Before generating, form a compact brief: subject/action; medium and rendering;
composition and focal point; palette/light/materials; required details; things
that must stay unchanged. Preserve a detailed user prompt rather than adding
unsolicited characters, props, slogans, or lore.

Where the brief leaves choices open:

- Ground them in this subject and intended use. Name observable qualities:
  cut-paper silhouettes, dry-brush edges, brushed aluminium, overcast daylight,
  or a restricted ink palette. Avoid empty quality incantations such as
  "masterpiece, premium, cinematic, ultra-detailed, 8K".
- Do not automatically add glossy plastic surfaces, excessive bloom/HDR,
  airbrushed skin, interchangeable faces, neon gradients, floating particles, or
  decorative symbolic filler. Use them only when they serve the brief or are
  requested.
- Do not replace those defaults with another universal recipe. Flat vectors,
  risograph grain, distressed paper, monochrome, and deliberate asymmetry can
  become just as interchangeable. Roughness is not proof of intent.
- Prefer one coherent visual language and a clear hierarchy over piling on
  incompatible styles or detail. Specific, relevant observations beat decorative
  clutter.
- Express the desired result positively; add a short, task-specific avoid list.
  "No AI slop" alone is not actionable art direction.

For examples and task-specific checks, read
[art direction](references/art-direction.md). Examples are alternatives, not a
house style to apply to every request.

## 3. Use the existing Python binding

Check `await imagegen.providers()` first. If none are active, explain that an
image-generation driver must be enabled. A listed driver may still require
sign-in. Do not manufacture a replacement SDK, ask for credentials in chat, or
silently switch to a paid API. If several drivers are active, select one
explicitly according to the user's request or ask if the choice matters.
Credentials remain with the provider extension.

Use `await imagegen.references(after=0, limit=50)` to discover current-session
uploaded/tool images when needed. Pages count transcript rows, not images: an
empty image page is not the end while `has_more` is true. Use returned
`reference` values or existing local image paths; never guess transcript
identifiers. At most five references are accepted. Local reference files must
total at most 5 MiB; each transcript reference must be at most 5 MiB.

After preparing `brief`, `references`, and the chosen `driver`, the call shape
is:

```python
result = await imagegen.generate(
    prompt=brief,
    references=references,
    provider=driver,
    output="output/imagegen/asset-v1.png",
)
show_image(result.path)
```

Choose a meaningful, unused `.png` destination; this is an example, not an
instruction to generate without a brief. Omit `references` when unused and
`provider` when exactly one driver is active. Request
`transparent_background=True` when the asset needs real transparency. Outputs
are PNG, at most 5 MiB. Use only parameters the binding exposes: framing or
aspect ratio can be described in the prompt, but are not guarantees. Do not
invent size, quality, seed, mask, or fidelity arguments, a native `image_gen`
tool, or a CLI fallback.

For edits, state "change only X; preserve Y" and repeat essential invariants on
each authorized revision. References guide generation; they are not a guarantee
of exact identity or pixel preservation. Preserve originals and give variants
new names.

Never automatically retry an uncertain, interrupted, or cancelled generation:
the provider may already have completed and charged it. Report the outcome and
any request identifier; do not hide a retry, change driver, or fall back to
another service. If complete output was retained after a storage failure,
recover that file before considering another request.

## 4. Inspect, diagnose, and deliver

Open the actual output with `show_image` before claiming it meets the brief. If
it exceeds the viewing limit, inspect a downscaled copy or crops while
preserving the original. If visual inspection is unavailable, disclose that
instead of claiming a review.

Check:

- Subject, action, composition, crop, focal hierarchy, and readability at the
  intended display size.
- Anatomy, faces, hands, object continuity, perspective, and unintended
  background objects.
- Requested medium and materials; no automatic generic finish or irrelevant
  decorative filler.
- Reference identity, character details, brand constraints, edit invariants, and
  continuity across related assets.
- Text, labels, factual relationships, transparency edges, and task-specific
  requirements. Verify facts separately; plausible-looking imagery is not
  evidence.

If another generation is authorized, name the concrete defect and make a
targeted revision while retaining what worked. Do not repeatedly ask for "more
premium" or "less AI". If the defect can be fixed reliably in code or an
editable source, prefer that to another generation.

For project assets, keep the chosen final in the workspace and update its actual
consumers; do not leave a live project referencing a temporary preview. Never
overwrite an existing asset without permission. Present the image and saved
path, briefly describe important choices, and disclose remaining defects or
unverified constraints. Do not claim pixel accuracy, seamless tiling, an
editable vector, or inspection you did not establish.
