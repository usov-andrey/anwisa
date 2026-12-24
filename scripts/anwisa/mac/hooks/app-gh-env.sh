#!/bin/sh
# Hook children inherit PATH and SORTIE_* from Sortie. Use the renewing shim
# even if the hook starts with a different PATH or an explicit start-up token.
if [ -f "@DIR@/app.json" ] || [ "${SORTIE_GH_TOKEN_FILE:-}" = "@DIR@/.app-token/token.json" ]; then
  if [ ! -x "@DIR@/app-bin/gh" ]; then
    echo 'app token: gh shim is unavailable' >&2
    exit 1
  fi
  unset GH_TOKEN GITHUB_TOKEN
  export PATH="@DIR@/app-bin:$PATH"
fi
