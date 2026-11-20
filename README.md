# osx-touchid-secrets

A tiny CLI that keeps secrets in the macOS login keychain and asks for **Touch ID**
(falling back to your login password) every time one is read or changed.

- Secrets are created by the signed `secret` binary, so the keychain ACL trusts only it.
  Any other app (including `security find-generic-password`) gets a macOS password dialog.
- Access is tied to the signing certificate + identifier, so rebuilding doesn't break it.
- Values are never echoed by `set` or `import`.

## Install

Requires Xcode command line tools and an Apple Development signing identity
(`security find-identity -v -p codesigning`).

```sh
make install          # installs to ~/.local/bin/secret
```

Then add to `~/.zshrc`:

```zsh
source ~/Development/personal/osx-touchid-secrets/shell/secret.zsh
```

## Usage

```sh
secret set OPENAI_API_KEY             # hidden prompt
secret set SSH_DEPLOY_KEY < key.pem   # or from stdin (multi-line OK)
secret list
secret get OPENAI_API_KEY
secret delete OPENAI_API_KEY

# One Touch ID prompt for several secrets:
loadsecret OPENAI_API_KEY GITHUB_TOKEN          # export into current shell
withsecrets OPENAI_API_KEY -- python script.py  # only for one command

# Secrets as arguments: {NAME} placeholders are replaced ({{ / }} for literal braces)
withsecrets -- commandA --secret '{SECRET_VAR}' --usr '{SECRET_VAR_USER}'
ws commandA --secret '{SECRET_VAR}'   # ws = withsecrets --
```

Placeholders and env names can be combined, and all of them share one Touch ID prompt.
Text in braces that isn't a valid name (`{}`, `{a: .b}`) is left untouched; an unknown
name is an error rather than being passed through. Note that command-line arguments are
visible to other processes running as you (`ps`), so prefer env vars when a tool supports them.

```sh

# Migrate an existing env file (KEY=value / export KEY=value lines; quotes, escapes
# and ` #` comments follow dotenv rules, empty values are skipped):
secret import ~/.secrets
```

With [direnv](https://direnv.net), a project `.envrc` can contain
`eval "$(secret env OPENAI_API_KEY)"`.

Avoid loading secrets at shell startup — every new terminal would prompt.

Converting existing tools to use `secret`: see [docs/INTEGRATION.md](docs/INTEGRATION.md).
