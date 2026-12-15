# Security Policy

Say Here hears your voice, sees your screen and can paste into other apps, so we take security reports seriously.

## Reporting a vulnerability

**Please report privately. Don't open a public issue.**

Open a private GitHub security advisory: go to the **Security** tab of this repository and click **Report a vulnerability**. Please include:

- what an attacker could do, and under what conditions
- steps to reproduce, or a proof of concept
- the Say Here version (**Settings → About**) and your macOS version

We'll confirm we received it, keep you updated while we work on a fix, and credit you in the release notes if you'd like.

## Scope

- **In scope:** the macOS app in this repository and its update mechanism (Sparkle). Also in scope: how the app talks to the hosted service at say.here, including sign-in, tokens and uploads.
- **Also welcome:** problems with the say.here service itself, reported the same way. Its code isn't in this repository.
- **Out of scope:** issues that require an attacker who already controls your Mac or your user account.

## Supported versions

Only the latest release gets security fixes. The app updates itself, so please make sure you're on the latest version before reporting.
