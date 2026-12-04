# oplat

The platform layer that ovg, o3d, onimite, oicut's viewer and the apps built
on them will run on in place of SDL3: written in Odin over `core:` and the OS-native
`vendor:` packages, so an app is one binary with nothing shipped beside it. It
is a small set of abstractions over the OS and the GPU, not SDL's API and not
a renderer. Its users change their code to fit it, and their CPU renderers
stay in them.

- `window/`: windows, their events and input, the custom border (hit tests),
  live resize, cursors, the clipboard, display scale and refresh, and showing
  CPU pixels. Wayland, Win32 and AppKit; on Linux, Wayland only, with no X11.
- `gpu/`: Vulkan 1.3 (Linux, Windows) and Metal 3 (macOS), as below. No CPU
  backend, and no Direct3D: oksl's DXBC has only run on WARP and vkd3d, and
  D3D12 has no shader pointers.
- `audio/`: one push-based f32 playback stream, at the source's rate and
  channel count. WASAPI, CoreAudio and PipeWire.
- `work/`: threads for an app and the libraries it runs (ovg's and o3d's CPU
  renderers, oicut's codecs), as lanes: threads that run the same code in
  step, each on its share. Lane code asks which lane it is (`lane_here`),
  takes its share (`lane_range`), meets the other lanes at sync points
  (`lane_sync`) and hands them what one lane worked out (`lane_broadcast`).
  It takes no pool, and alone on a thread it is one lane. `run_lanes` starts
  lanes for one call. `Async` keeps them for work nobody waits for: they
  tick in step, building what the caches are asked for, High builds before
  Low. `Cache(K, V)` is a handle to a cache an `Async` holds: one value per
  key, checked by a generation hash and sharded by core. Lookups never block
  and return the previous value while a new generation builds. A build runs
  on one lane, or wide on all of them; one that needs an entry not yet made
  gives up its turn and runs again after it. A value is stored as soon as it
  is built, waiting only for whoever still holds the old one. The app counts
  its frames with one `async_tick` for every cache; unused entries are
  evicted at the start of a tick, and a build nobody wants any more is
  stopped.

The packages import nothing of each other (`make check`). Each OS's backend
is picked by file name (`_linux.odin`, `_darwin.odin`, `_windows.odin`), with
no table of procs at run time.

macOS support starts at the oldest release Apple still patches: macOS 15
today, which has Metal's residency sets and CADisplayLink. The floor rises
as Apple drops releases.

oplat is built and tested with Odin dev-2026-12 (nightly 709b1cf). Odin
releases before dev-2026-11 lack `vendor:darwin/AudioToolbox`, which
`audio/` uses on macOS.

## `gpu/`

After Sebastian Aaltonen's "No Graphics API": `gpu/` tracks nothing. The
caller owns memory, lifetimes and barriers; `gpu/` hands out only what
several libraries share, such as table slots.

- Memory comes in slabs of three kinds: GPU only, CPU writes, and CPU reads
  (cached). A slab has a GPU pointer, and a CPU pointer when the CPU can see
  it; callers carve their slabs up themselves. A slab is a range of a block
  of its kind, found by two-level segregated fit (TLSF) in a table beside
  the block, or a block of its own when it's over 16 MB, so making one is a
  table row, not a driver allocation, and thousands can live. A kind's
  first block is 2 MB and each new one twice the largest alive, up to 32
  MB, so a program holds about what it uses. Where Vulkan or Metal wants a buffer object (index buffers, copies),
  `gpu/` takes a pointer and finds its slab by address.
- Textures are indices into one shared table, from a free list:
  `texture_create` takes a slot and `texture_destroy` gives it back. A
  texture's memory is a range of a block of textures, sized as a slab's
  blocks are and found by the same TLSF, at the image's alignment (a block
  of its own when it's over 16 MB), so making one asks the driver for no
  memory. A block of textures has no buffer over it, so no texture aliases
  a slab. Every texture's contents are undefined until `texture_init(r,
  t)`, in a recorder, before its first use, as in No Graphics API; for a
  new texture's fresh bytes, right before that use or in any earlier
  submit.
  Samplers are fixed: every combination of filter and address mode, named
  by `gpu.sampler(desc)`, with nothing to create or free.
- A caller that knows its textures' lifetimes places them itself, in
  heaps, as No Graphics API does: `heap_create(size)` is one driver
  allocation in the device's texture memory type, `texture_size_align`
  gives the bytes and alignment a texture takes there, and
  `texture_place(desc, heap, offset)` makes one at the caller's offset.
  Which bytes hold what, and when they hold something else, is the
  caller's: a frame's transient textures can share a heap by lifetime,
  apart from the long-lived ones `texture_create` holds. A placed texture
  needs `texture_init` again before its first use after another texture
  used its bytes, right before the barrier that orders that use after the
  earlier work on those bytes, and on Vulkan that barrier makes its layout
  change, with its own stages (on Metal there is nothing to do).
  The caller destroys a heap's textures and waits for its last use before
  `heap_destroy`.
- Each draw or dispatch gets a push block of up to 128 bytes, which the
  caller fills and `gpu/` doesn't read: pointers, table indices and small
  values. It is the caller's Odin struct, which the shader declares field for
  field. Larger uniforms go in a slab behind a pointer. Shaders pull their
  vertices from buffers, so there are no vertex layouts; indexed draws use
  the hardware's index buffer.
- Commands: draws, compute dispatches, copies (buffer to texture, texture to
  buffer, texture to texture, buffer to buffer), and coarse barriers the
  caller declares between stages. A pass has several colour targets, each
  with its own blend, an optional depth target, load, clear and store per
  target, optional 4x MSAA with a resolve, and the mip level it draws into.
  A pass can be timed: `pass_ticks` reads the GPU clock at its start and end
  once the submit is done.
- A submit returns a point on one timeline. The CPU waits on it, or another
  submit waits for it on the GPU; freeing memory, fences and ordering work
  across threads all use it. Any thread can record, and submit takes a lock.
- A surface is made from native handles. Acquiring an image never blocks and
  may return none.
- Shaders arrive as SPIR-V or MSL, at run time. oksl emits them for the
  layout in [GPU_LAYOUT.md](GPU_LAYOUT.md); `gpu/` imports nothing of oksl.

### On Metal

Checked on the M4 (macOS 27) on 2026-11-28, with two probes over
`vendor:darwin/Metal`. GPU pointers inside a `setBytes` struct work in
kernels and fragment shaders. One buffer of `MTLResourceID`s reads as
`texture2d<float>`, `texture2d_array<float>`, `texture2d<uint>` and
read-write storage textures through a header of typed pointers at
`[[buffer(1)]]` (two typed views can't share the slot itself), with samplers
from a second buffer, so Metal's table needn't split by type. A texture
written as storage then reads through its sampled view after an explicit
barrier. A texture read through the wrong view type silently reads 0, which
no validation reports. Residency sets work on the queue
or on the command buffer, as does `useResource`, including a texture added
while an earlier command buffer is in flight. Without any residency the same
work still passes, and only Metal's shader validation turns it into zeros, so
the tests run under `MTL_SHADER_VALIDATION=1`.

Timestamps on the M4 (2026-11-29) come only at stage boundaries, not at
draws, blits or dispatches, so a pass is what gets timed. The GPU's clock is
the CPU's, in nanoseconds. A pass's fragment-stage samples can land after
its command buffer's later commands: a blit resolving them read the previous
submit's in 35 of 300 rounds, even from a second command buffer waiting on
the first, and the CPU reading them once the submit's point was done never
did. A pass with no draws samples no fragment stage.

Metal's shader validation (`MTL_SHADER_VALIDATION=1`) on the M4 (macOS 27)
gets derivatives wrong inside a function that isn't inlined, and reports
nothing: `dfdx(gl_FragCoord.x)` read 97.25 where it is 1, and o3d's sprites,
sampling with such gradients, read their coarsest mip. oksl marks every
function it emits for oplat `always_inline` (v0.1.16), so images compared
under shader validation hold.

## Order

Each step ships, and nothing breaks between steps.

1. oplat on its own. Example apps and tests shape `window/`, `gpu/` and
   `audio/`, on native backends from the start; the siblings don't change.
2. `gpu/` grows in rungs, each needing one more thing from oksl, so the two
   are debugged together. Rung 1 carries most of oksl's work (the push
   syntax, Odin layout, SPIR-V 1.6, reflection, the VM taking push bytes);
   rung 5 is nearly all `gpu/`'s, as oksl already emits sample masks. The validation layers point at `gpu/`, spirv-val
   or Metal's compiler at oksl's output, and oksl's CPU VM at the shader's
   logic.

   | Rung | oksl emits |
   |---|---|
   | Clear, then a full-screen triangle coloured from the push block | the push block, SPIR-V 1.6 |
   | Vertices through a pointer, indexed, with reversed-Z depth | buffer pointers |
   | A textured quad | the texture and sampler tables |
   | Compute writing a storage image and CPU-readable memory, polled over frames in flight | storage images |
   | 4x MSAA stored, loaded again and resolved | sample masks |

3. Once the API holds, the siblings move. ovg, o3d and onimite go onto
   `gpu/`; onimite, oicut's viewer and the apps above them onto `window/`
   and `audio/`. Their own APIs change too, wherever that makes them
   simpler, more alike and more idiomatic Odin: none is bound to what it is
   today. Each port is judged as the sibling judges its renderers today
   (ovg: its exact-truth tests, and its software renderer within its
   tolerance), not by matching its SDL_GPU code, and once every sibling has
   moved nothing imports `vendor:sdl3`.
4. Later, the web, through WebGPU, not WebGL, which has no compute, storage
   buffers or texture tables. `window/` and `audio/` come first, as a canvas
   showing CPU pixels and WebAudio; `gpu/` follows once WebGPU's texture
   tables ship in browsers.

## Examples and tests

Each example stands in for what a sibling needs:

| Example | Stands in for |
|---|---|
| A window showing CPU pixels | ovg's and o3d's CPU renderers |
| The rungs above | everyone |
| Offscreen render and readback, no window | onimite's renders, ovg's `read_image` |
| Two colour targets, then level l of a texture drawn from l-1 | ovg's motion blur, o3d's mip pass |
| A worker thread rendering into a texture the window thread samples | onimite's preview |
| A tone | oicut's viewer |

The tests are mostly offscreen: clears, full-screen passes and compute,
checked against oksl's CPU VM running the same shader. The examples and
tests pin oksl at a tag and run its `okslc`; the packages never import it. On
Linux with no GPU they run on lavapipe, opened like any Vulkan driver.

## Still open

- What a GPU-driven renderer wants beyond today: pointers stored in memory
  (per-instance meshes) and indirect draws aren't in `gpu/` yet, and handles
  read at a run-time index (per-instance materials), which
  [GPU_LAYOUT.md](GPU_LAYOUT.md) allows, aren't in oksl yet. Each waits until
  a sibling needs it and its cost in oksl's CPU VM is measured. Handles behind
  a pointer at constant indices are in.
- Whether Vulkan's GENERAL image layout costs speed on RADV, NVIDIA and
  Intel; still to measure.
