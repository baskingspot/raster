# raster: A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

markdown := "README.md AGENTS.md CHANGELOG.md docs/content docs/config.toml docs/slop .github"

[private]
default:
    @just --list

[doc("Unit tests; args pass to the build: just test -Doptimize=fast")]
[group("test")]
test *ARGS:
    zig build test --summary all {{ ARGS }}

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
    ziglint fmt --check src test docs/examples build.zig
    nix fmt -- --ci
    oxfmt --check {{ markdown }}
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src test docs/examples build.zig
    nix fmt
    oxfmt {{ markdown }}
    just --fmt

[doc("Everything CI runs: the tests, oracle, benchmarks, lint, guide examples, and site build")]
[group("ci")]
ci: test oracle bench-smoke lint doc-examples doc

[doc("Compile and run the guide examples as a separate consumer of the package")]
[group("docs")]
doc-examples:
    cd docs/examples && zig build test --summary all

[doc("Build the site into zig-out/site/raster/: the guide (Zola, from docs/) and the API reference (docgen JSON, rendered by the theme's api.html) under api/. The router in baskingspot/site serves /raster/... from it")]
[group("docs")]
doc: api
    baskingspot-docs build raster

[doc("Edit the guide with live reload (http://127.0.0.1:1111), API reference included")]
[group("docs")]
guide: api
    baskingspot-docs serve raster

# The API reference data. docgen comes from the baskingspot flake's docs shell,
# so this is not a Zig build dependency.
[private]
api:
    docgen --root src/root.zig --title raster --repo-url https://github.com/baskingspot/raster --rev main --format json --out docs/data

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy
