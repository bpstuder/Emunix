# The `[emunix]` pacman repository

Packages that are not in the official Arch repositories — the ES-DE frontend and its
`freeimage` dependency, `ryzenadj`, the updater, default themes — are built from `packages/`
and published as a pacman repository on GitHub Pages:

```text
https://bpstuder.github.io/Emunix/
```

`build/build-image.sh` consumes it: the image build installs `emunix-keyring`, `ryzenadj`,
`freeimage` and `emulationstation-de` from `[emunix]` with signature checking on. Nothing is
installed from it at runtime (see below).

## Layout

```text
packages/<name>/PKGBUILD   one directory per package; sources are pinned (release tarball +
                           sha512, or a pinned VCS commit for an AUR-shaped package)
packages/order             the build order: a dependency is built before its dependent
packages/emunix-keyring/   the public half of the signing key and the [emunix] stanza
build/repo-build.sh        builds every PKGBUILD in the Arch container, signs, repo-adds
build/repo.sh              runs repo-build.sh in the container and optionally publishes
```

## Build order

`build/repo-build.sh` builds `packages/order` top to bottom, not the alphabetical directory
order, and installs each package into the build container as soon as it is built (the
`emunix-keyring` package excepted: it is not a build dependency, and its `.install` adds the
`[emunix]` stanza, which would make every later `pacman` call require a repository the build
container does not serve). That matters because `emulationstation-de` lists `freeimage` in
`makedepends`: `makepkg --syncdeps` resolves against the container, where `freeimage` is not in
any official repository, so it must already be installed there. The script fails if
`packages/order` and the `packages/*/` directories disagree, so a new package cannot be added
unordered.

The AUR-shaped packages are pinned to the AUR commit their PKGBUILD came from, recorded in a
comment at the top of each PKGBUILD, and to a checksummed source tarball.

## Signing key

The repository is signed with a **GPG** key: pacman verifies repository and package
signatures with GnuPG, so unlike the minisign update manifest (`update/README.md`) the repo
cannot use a minisign key. The key is an **Ed25519** key — the same algorithm family as the
update-signing key.

- **Private half:** BP's. It never enters this repository, the image or CI. Point
  `EMUNIX_GPG_KEY` at it (default `~/.emunix/repo.key`); `build/repo.sh` mounts it read-only
  into the build container.
- **Public half:** committed at `packages/emunix-keyring/emunix.gpg`, with the trusted
  fingerprint in `packages/emunix-keyring/emunix-trusted`. The image carries it at
  `/usr/share/pacman/keyrings/emunix.gpg`.

Generate the pair and export both halves with:

```sh
gpg --batch --passphrase '' --quick-gen-key 'Emunix Repo <repo@emunix.local>' ed25519 sign 0
FPR=$(gpg --list-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')
gpg --export "$FPR" > packages/emunix-keyring/emunix.gpg
echo "$FPR:4:" > packages/emunix-keyring/emunix-trusted

# Private half: BP's, never committed. repo.sh reads ~/.emunix/repo.key by default
# (or $EMUNIX_GPG_KEY). The export prompts for the passphrase if the key has one.
mkdir -p ~/.emunix
gpg --export-secret-keys "$FPR" > ~/.emunix/repo.key
chmod 600 ~/.emunix/repo.key
```

`repo-build.sh` refuses to publish any package or database that is unsigned, and refuses to
publish if a signature does not verify against the committed public half. It never prints
the private key. Keep the private key unprotected: `repo-build.sh` signs non-interactively
in the container, so a passphrase-protected key cannot sign there.

## Building and publishing

```sh
EMUNIX_GPG_KEY=~/.emunix/repo.key ./build/repo.sh            # build + sign + verify
EMUNIX_GPG_KEY=~/.emunix/repo.key ./build/repo.sh --publish  # ... and push to gh-pages
```

`--publish` replaces the contents of the `gh-pages` branch with the built database and
packages and pushes it. It is never run automatically. GitHub Pages must be enabled for the
repository (Settings → Pages → Deploy from a branch → `gh-pages`).

## Using the repository

The `emunix-keyring` package installs the public key and the stanza:

```sh
sudo pacman -S emunix-keyring
sudo pacman-key --init
sudo pacman-key --populate emunix
sudo pacman -S emulationstation-de    # pulls freeimage and ryzenadj from [emunix]
```

Or add the stanza by hand and trust the key:

```sh
sudo tee -a /etc/pacman.conf >/dev/null <<'EOF'

[emunix]
Server = https://bpstuder.github.io/Emunix/
SigLevel = Required DatabaseRequired
EOF
sudo pacman-key --init && sudo pacman-key --populate emunix
```

## This repository is for image builds, not runtime installs

The root filesystem is mounted read-only (`fstab`: the rootfs partition by its PARTUUID, mounted `ro`). Pacman
writes a package's files into `/`, so `pacman -S` cannot install anything at runtime, no
matter which repository it comes from. `/var/lib/pacman` lives on the persistent `var`
partition and the `/etc` overlay keeps `/etc/pacman.conf` (and therefore the `[emunix]`
stanza) writable, but that only makes the database and configuration persistent — it does
not make the root writable. The repository exists so an **image build** can install packages
that the official repositories do not carry; a running device gets new packages from a new
image (the signed update manifest, `update/README.md`).

## Proof that no private key ships

`build/repo-build.sh` reads the key from outside the tree and never prints it; the image
carries only `emunix.gpg`. To check any checkout or mounted image (the docs and the test quote
the markers, so they are excluded — a real key file would not be one):

```sh
grep -rIq --exclude-dir=.git --exclude-dir=work --exclude-dir=out \
  --exclude='*.md' --exclude='*.sh' -- 'BEGIN PGP PRIVATE KEY BLOCK' .   # expected: no output, rc=1
grep -rIq --exclude-dir=.git --exclude-dir=work --exclude-dir=out \
  --exclude='*.md' --exclude='*.sh' -- 'minisign encrypted secret key' . # expected: no output, rc=1
```
