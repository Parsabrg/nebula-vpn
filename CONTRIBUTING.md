# Contributing

Bug reports and pull requests are welcome. For a security problem, see
[SECURITY.md](SECURITY.md) instead. Everyone taking part follows the
[code of conduct](CODE_OF_CONDUCT.md).

## Before a pull request

- One change per pull request; keep it to what the change needs.
- Make it work for anyone, not only for the setup it was tested on. Detect a
  condition while running instead of listing the addresses, networks, servers or
  devices where it was seen, and keep defaults right for a new installation with
  a single server. Say in the pull request what it was tested on.
- Run the checks for each part you touched (`docs/development.md` has the setup):

  | Part | Checks |
  | --- | --- |
  | `services/*` | `ruff check`, `ruff format --check`, `mypy`, `pytest` (coverage at least 95%) |
  | `apps/admin` | `npm run check` |
  | `apps/mobile` | `dart format --set-exit-if-changed lib test`, `flutter analyze --fatal-infos`, `flutter test` |
  | shell scripts | `shellcheck` |

- Changed a Python dependency? Run `make locks` and commit the
  `requirements.lock` files it changes.
- `install.sh` must stay safe to run again on an installed server. When a
  default changes, servers that already have a value keep it.
- Update the docs the change affects in the same pull request (README,
  `docs/runbooks`, `CHANGELOG.md`).
- A big change (a new protocol, a new server role, a new platform): open an
  issue or write an ADR in `docs/adr/` first.

## Notes

- Text in the repository is for people who use or change Nebula. Plans, to-do
  lists, audit notes and details of one deployment stay out of it.
- Never commit secrets, server addresses, or anything that identifies users.
  CI runs gitleaks on every pull request.
- Contributions are under the GPL-3.0 licence of this repository.
