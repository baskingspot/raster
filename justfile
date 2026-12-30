# raster: A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests")]
[group("test")]
test:
    zig build test --summary all

[doc("Check every pixel of generated polygons against exact arithmetic. Needs Python 3.10")]
[group("test")]
oracle:
    python3 test/oracle.py --samples 32
    python3 test/oracle.py --samples 32 --growing
    python3 test/oracle.py --glyph

[doc("Run benchmarks (fast by default); args pass to the binary: just bench --benchtime=250ms --filter=Fill")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the suite builds and runs, without measuring")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint (rules and fmt), baskingspot-lint, nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src test build.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src test build.zig
    nix fmt
    oxfmt README.md AGENTS.md .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test oracle bench-smoke lint
