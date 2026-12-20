# Contributing to Clay

Thanks for helping. This page covers setup, tests and pull requests.

## Set up

Follow the quick start in [README.md](README.md). Then turn on the Git hooks,
which scan staged changes for secrets before each commit:

```sh
git config core.hooksPath .githooks
```

The hook needs [Gitleaks](https://github.com/gitleaks/gitleaks) 8.30.1 on your
`PATH`.

## Run the tests

```sh
mix test                   # one file or the whole suite; creates the test database
bin/test-affected          # only the test areas your branch touches
mix precommit              # compile with warnings as errors, check formatting, run the suite
mix test.full              # the suite plus integration tests whose tools are installed
make viewer-unit           # the 3D viewer's node tests
make plugin-tests          # the gated plugins' pytest suites
```

Tests that need real external tools (OpenSCAD, Python, Docker, Bambu Studio)
carry the `:integration` tag. `mix precommit` and `bin/test-affected` skip
them by default. Pass `--integration` to `bin/test-affected` to include them.

A few rules keep the suite fast and reliable:

- Every test module declares one `@moduletag area: ...` from
  `test/support/areas.exs`. Add new test files to that map.
  `test/test_areas_test.exs` checks it.
- Use `Clay.TestCase`, `Clay.DataCase` or `ClayWeb.ConnCase`.
- Start processes with `start_supervised!/1`.
- Don't sleep in tests. Wait on a message, a monitor or `:sys.get_state/1`.
- Pass dependencies in rather than changing application config. A test module
  that must touch shared state runs with `async: false` and says why in a
  `# shared:` comment.
- A non-integration test must finish within 40 seconds.

## Code style

- Run `mix format`. CI checks it.
- Fix every compiler warning. CI compiles with `--warnings-as-errors`.
- UI code uses Clay's component library, `ClayWeb.UI`. The `/design` page in a
  dev server shows every component, and [docs/DESIGN.md](docs/DESIGN.md)
  explains the design language.
- Use `Req` for HTTP requests.
- Keep comments short and about intent.

## Docs are contracts

The files in [docs/](docs/) describe how each area behaves: scenes, assembly,
plugins, the agent, laser cutting, Compare and more. Code comments cite their
sections by number. When you change behavior, update the matching doc in the
same pull request, and keep section numbers stable.

## Specs

[.spec/](.spec/README.md) holds Clay's behavior contracts, checked with
[Ancora](https://hex.pm/packages/ancora). Tests tag the requirements they prove
with `@tag spec: "<requirement-id>"`. When you change behavior a subject covers,
update its requirements and tagged tests in the same pull request. Before review,
run:

```sh
mix spec.validate
mix spec.check --base origin/main
```

CI runs the same check as an advisory job. Ancora reads the specs and the call
graph of tagged tests. It never runs tests, so the suites above still decide.

## Pull requests

- Branch from `main` and keep each pull request to one change.
- Use a [Conventional Commits](https://www.conventionalcommits.org) title, such
  as `fix(export): keep plate names on Export again`.
- Start the description with the problem, then how you solved it and how you
  tested it.
- CI runs the Elixir suite in shards, the viewer and plugin tests and a secret
  scan. All of them must pass.

## License

By contributing, you agree that your contributions are licensed under the
[MIT License](LICENSE).
