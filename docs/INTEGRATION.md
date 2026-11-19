# Integrating tools with `secret`

Instructions for converting a tool that reads secrets from environment variables so
its secrets come from `secret`, a Touch ID–gated keychain CLI, instead of plaintext
files or shell exports.

## What `secret` is

- `secret` is a CLI at `~/.local/bin/secret` that stores secrets in the macOS login
  keychain under the service `touchid-secrets`, keyed by name.
- Names are env-var style: letters, digits and underscores, not starting with a digit
  (e.g. `OPENAI_API_KEY`). Use the same name as the env var the tool already reads.
- Every read requires the user to approve with Touch ID (or their login password).
  **One prompt per `secret` invocation**, regardless of how many secrets it reads.
- Only the `secret` binary can read the items silently. Other programs, including
  `security find-generic-password`, get a macOS password dialog. Don't use `security`.

### Commands

| Command | Purpose |
|---|---|
| `secret list` | Print stored names, one per line. No prompt. |
| `secret get NAME` | Print the value to stdout. No trailing newline when stdout isn't a terminal. |
| `secret env NAME...` | Print `export NAME='value'` lines, shell-quoted, for `eval`. |
| `secret exec [NAME...] -- CMD [ARGS]` | Run CMD with each NAME set in its environment, and every `{NAME}` in ARGS replaced with the value (`{{` / `}}` are literal braces). Uses `execvp`, so CMD replaces `secret`: same PID, exit code and signals. |
| `secret set NAME` | Store a value from a hidden prompt, or from stdin if piped. |
| `secret import FILE` | Store every `KEY=value` / `export KEY=value` line from an env file. |

Exit codes: `0` success, `1` failure (authentication denied or cancelled, unknown name,
keychain error; the message goes to stderr), `2` usage error.

## Core principle: change how the tool is launched, not the tool

A tool that reads `os.environ["X"]` / `process.env.X` / `os.Getenv("X")` **needs no code
changes**. Wrap its launch in `secret exec` so the variable exists only in that process's
environment:

```sh
secret exec X -- tool args...
```

Only change application code when launching through a wrapper isn't possible (see
"Fetching at runtime" below). Keep the existing env-var reading code either way, so the
tool still works in CI, containers and anywhere else the variable is provided directly.

## Decision guide

### 1. Tool reads env vars → wrap the launch

Find every place the tool is started and wrap it there:

```sh
# shell function or alias (~/.zshrc)
mytool() { secret exec API_KEY API_SECRET -- command mytool "$@"; }

# wrapper script
#!/bin/sh
exec secret exec API_KEY -- /path/to/real-tool "$@"

# Makefile
run:
	secret exec DATABASE_URL -- python -m app

# package.json
"scripts": { "dev": "secret exec STRIPE_KEY -- next dev" }

# direnv .envrc: loads when you cd into the project, one prompt
eval "$(secret env API_KEY API_SECRET)"
```

Docker: `-e NAME` without a value copies NAME from the caller's environment, so the
secret never appears in the command line:

```sh
secret exec API_KEY -- docker run -e API_KEY image
```

MCP servers and other JSON/YAML-configured launchers: replace the plaintext `env` block
with a `secret exec` command:

```json
{
  "command": "secret",
  "args": ["exec", "API_KEY", "--", "npx", "-y", "some-mcp-server"]
}
```

### 2. Tool takes secrets as command-line arguments → placeholders

```sh
secret exec -- tool --token '{API_TOKEN}' --user '{API_USER}'
```

Single-quote the placeholders so the shell doesn't touch the braces. Arguments are
visible to other processes running as the user (`ps`). If the tool can also read the
value from an env var, use option 1 instead.

### 3. Tool loads a `.env` file (dotenv etc.)

Remove the secret values from `.env` (non-secret config can stay) and launch with
`secret exec` as in option 1. dotenv libraries don't override variables that are already
set by default (python-dotenv `override=False`, Node `dotenv` default), so values from
`secret exec` win. Make sure the code doesn't pass `override=True`.

### 4. Fetching at runtime (only when wrapping isn't possible)

Use this for long-running processes that need a secret later, or apps launched by
something you can't wrap. Prefer the env var when it's set, otherwise run `secret get`
as a subprocess with **no shell**, capture stdout, and treat a non-zero exit as
"unavailable":

```python
import os, subprocess

def get_secret(name: str) -> str:
    if value := os.environ.get(name):
        return value
    result = subprocess.run(["secret", "get", name], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"secret {name} unavailable: {result.stderr.strip()}")
    return result.stdout
```

```typescript
import { execFileSync } from "node:child_process";

export function getSecret(name: string): string {
  const fromEnv = process.env[name];
  if (fromEnv) return fromEnv;
  // throws if `secret` exits non-zero (denied, missing, etc.)
  return execFileSync("secret", ["get", name], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
}
```

```go
func getSecret(name string) (string, error) {
	if v, ok := os.LookupEnv(name); ok && v != "" {
		return v, nil
	}
	out, err := exec.Command("secret", "get", name).Output()
	if err != nil {
		return "", fmt.Errorf("secret %s unavailable: %w", name, err)
	}
	return string(out), nil
}
```

```sh
TOKEN="${TOKEN:-$(secret get TOKEN)}" || exit 1
```

Each call means one Touch ID prompt. If a tool needs several secrets, fetch them all
together at startup (`secret env A B C`, then parse the output) and keep them in memory.
Don't call `secret get` in a loop or once per request.

## Rules

- **Never write secret values to disk**: no caching to files, no generated `.env` files,
  no logs, no error messages, no debug output, no crash reports.
- **Don't put secrets in argv** when the tool can read an env var.
- **Don't eagerly load secrets at shell startup** (e.g. `loadsecret` in `.zshrc`). Every
  new terminal would prompt.
- **Interactive only.** Approval needs the user at the Mac's GUI session. Contexts with
  nobody there to approve, such as cron, launchd agents, CI and SSH sessions, will fail.
  Keep those on their existing mechanism (CI secrets, env vars), and make the code read
  env vars first so both paths work.
- **Fail clearly.** If `secret` exits non-zero, stop with a message naming the secret.
  Don't fall back to an empty string.

## Conversion checklist

1. **Inventory**: find where secrets are read. Search for `os.environ`, `os.getenv`,
   `process.env`, `os.Getenv`, `ENV[`, `std::env::var`, `$VAR` in scripts, plus `.env`
   files, config `env:` blocks and shell rc exports. List the variable names.
2. **Check they're stored**: `secret list`. Add missing ones with `secret set NAME`
   (the user types the value), or `secret import path/to/.env` for a whole file.
   Never echo or hard-code values while doing this.
3. **Pick an approach** per tool from the decision guide. Option 1 is the default.
4. **Update the launchers**: shell functions, scripts, Makefile/package.json targets,
   MCP or editor configs, `.envrc`.
5. **Remove plaintext copies**: delete values from `.env` files, rc-file exports and
   config files. Keep the variable *names* documented (e.g. in `.env.example`).
6. **Test**: run the tool, approve the prompt, check it works. Then cancel the prompt
   once and check it fails cleanly.
7. **Rotate** any secret that was ever committed, synced or backed up in plaintext.
