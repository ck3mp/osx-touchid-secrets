# Source from ~/.zshrc:  source /path/to/osx-touchid-secrets/shell/secret.zsh

# Export secrets into the current shell with a single Touch ID prompt.
#   loadsecret OPENAI_API_KEY GITHUB_TOKEN
loadsecret() {
  local exports
  exports="$(secret env "$@")" || return
  eval "$exports"
}

# Run one command with secrets in its environment only (not exported to the shell).
#   withsecrets OPENAI_API_KEY -- python script.py
alias withsecrets='secret exec'

# Placeholder-only shorthand: secrets are named inline as {NAME}.
#   ws curl -H 'Authorization: Bearer {API_TOKEN}' https://…
alias ws='secret exec --'

_secret() {
  local -a commands
  commands=(list get set delete env exec import help)
  if (( CURRENT == 2 )); then
    _describe 'command' commands
  elif [[ ${words[2]} == import ]]; then
    _files
  else
    compadd -- ${(f)"$(secret list 2>/dev/null)"}
  fi
}
(( $+functions[compdef] )) && compdef _secret secret
(( $+functions[compdef] )) && compdef _secret loadsecret
