# Art direction: specific choices, not a replacement template

Read this when a brief leaves the visual language open or an output looks
generic. The examples below show how to make choices. They do not impose a
default palette, medium, or level of polish.

## Convert vague taste into visible constraints

Weak: "Beautiful, professional, cinematic image of someone repairing a machine.
No AI slop."

One possible illustration direction: "An attentive mechanic leaning over an open
housing, with the working hands as the focal point. Cropped, observational
composition. Graphite contours with a few opaque colour shapes. Leave the bench
quiet enough to read the action. No floating technology symbols or gratuitous
glow."

A different photographic direction: "A close observational photograph of hands
aligning a worn metal linkage. Side-window light reveals the actual surfaces,
with plausible tool placement and unretouched material detail. No theatrical fog
or exaggerated HDR."

Neither is intrinsically better. Choose from the user's subject, references,
audience, and purpose. Do not add an age, appearance, costume, technology, or
story detail that conflicts with the brief.

## Common defaults to question, not ban

- Is dramatic rim lighting helping explain form, or merely making every image
  look like a film poster?
- Does the surface actually call for gloss, or did wood, skin, cloth, and metal
  all become the same smooth plastic?
- Does the face have the requested identity and distinctive proportions, or has
  it become a stock face?
- Do the background objects communicate something real, or are they
  pseudo-technical clutter?
- Are grain, paper texture, asymmetry, gradients, and geometric motifs
  intentional parts of the medium, or arbitrary overlays?
- Would the composition still work without sparkles, particles, glow, or
  excessive detail?

Follow an explicit user preference even if it chooses one of these treatments.
Avoiding clichés does not mean forcing minimalism or roughness.

## Use-case checks

### Character and narrative art

Separate identity and canon from optional staging. Preserve silhouette,
proportions, clothing, expression style, and important objects across
iterations. Do not "improve" a deliberately unusual face, body, or handmade
detail into generic glamour. For a scene, specify an intelligible action and
relationships rather than illustrating every noun separately.

### Photographs and products

Choose a plausible viewpoint, light source, materials, and degree of retouching.
Natural, candid, glossy, studio, and surreal photography are different
intentions, not a quality ranking. Inspect product geometry and exact labels. Do
not invent endorsements or imply that generated imagery documents a real event.

### Game assets

Match the existing asset language and intended display size. Specify view,
silhouette, palette, background or transparency, and needed consistency. Check
sprites at game scale. Verify animation continuity, atlas separation, alpha
edges, or texture seams when relevant. Generation alone does not establish them.
A painted concept is not automatically a production-ready sprite or seamless
tile.

### Diagrams and explainers

If correctness depends on labels, numbers, topology, or alignment, prefer
editable SVG, Mermaid, or code. Imagegen can supply an illustration or texture
around that structure. Check that labels and arrows really express the intended
relationships, not merely convincing visual noise. A generated UI mockup is not
a working interface.

### Assets in artifacts and websites

Use the actual context to choose crop, negative space, contrast, and visual
emphasis. Keep text, controls, and layout in the app rather than baking them
into an image unless the brief calls for that. Test the asset in its intended
layout and at narrow widths. Do not replace a requested bitmap with a
placeholder, or make a raster screenshot stand in for an interactive artifact.

## Diagnose before revising

Weak: "Make it less AI and more premium."

Better: "Keep the subject and composition. Remove the unrelated background
symbols and bloom. Restore the reference's angular nose and asymmetric
expression, and do not change the outfit."

Only make another generation within the user's authorized scope. Otherwise
report the specific defect and proposed correction. Never retry an uncertain
request just because you have not received a usable image yet.
