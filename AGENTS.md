# oplat working rules

oplat is the platform layer under ovg, o3d, onimite, oicut's viewer and the
apps built on them, replacing SDL3 so those apps ship as one binary with
nothing beside it. It has four packages that don't know about each other: `window/`, `gpu/`,
`audio/` and `work/`.

- Each backend follows its OS's own documented API, written as idiomatic
  Odin, and says which document it follows. Ask the user before any shortcut
  or deviation.
- No dependencies: only `core:`, `base:` and the OS-native `vendor:` packages
  (`vendor:darwin/*`, `vendor:directx/*`, `vendor:vulkan`). Never SDL, and
  never a `vendor:` package that bundles C (glfw, miniaudio, wgpu). Libraries
  the OS provides (libwayland-client, libxkbcommon, libvulkan) are opened at
  run time with `core:dynlib`, so a missing one is an error the caller sees,
  not a failed start.
- `window`, `gpu`, `audio` and `work` import nothing of each other, as `make
  check` enforces, and `work` (holding the worker pool and cache) imports only
  `core:` and `base:`, as libraries with no window or GPU (ovg's software
  backend, oicut's codecs) build on it.
  `gpu` defines the surface it draws to from native handles; the caller
  copies those from its window, so headless users never build window code.
- At each tag it holds only what one of its users calls. A user's own policy
  (a UI's frame clock, ovg's frame planning) stays in that user.
- Data-oriented: flat tables, referred to by index or handle; no caches without
  asking. Extra code is a liability.
- An OS's code is checked on that OS before it's tagged: Linux, macOS and
  Windows, each on a machine running it. A cross-compile only checks that it
  type-checks.
- A sibling's port onto `gpu` is judged as it judges its renderers today:
  ovg's against its exact-truth tests, and against its software renderer
  within its tolerance. Matching its SDL_GPU backend isn't the goal, and
  the port may differ from it wherever that is better.
- Every change is a gated commit (`make check test`), released as a lightweight
  tag; users pin a tag and never build from this working tree.
- Confirm with the user before every push or tag.
