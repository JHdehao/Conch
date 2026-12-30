## Summary
<!-- Briefly explain what this PR changes and why. -->

## Affected Areas
- [ ] iOS (`Conch/`)
- [ ] macOS (`Conch/`)
- [ ] Desktop / Headless (`desktop/`)
- [ ] Docs / CI

## Checklist
- [ ] No real hostnames, private IPs, Tailscale domains, tokens, or Apple `DEVELOPMENT_TEAM` committed
- [ ] For `desktop/` changes: `cd desktop && cargo test --locked` passes
- [ ] For `Conch/` changes: iOS-only APIs are guarded with `#if os(iOS)` so macOS builds stay clean
- [ ] Contribution complies with [CONTRIBUTING.md](CONTRIBUTING.md) (GPL-3.0 + maintainer relicensing notice)
